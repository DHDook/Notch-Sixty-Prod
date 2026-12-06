// E31 S3: reference-lab probe for the lip-sync total. At the eight standard rates it builds a stereo graph with a
// linear-phase EQ (the core's design, run as a program FIR), an EXTERNAL rack stage with a fake processor (a pure delay of
// its declared latency), a LANE_DELAY satellite alignment on lane 0 and protection with a look-ahead, then plays an impulse
// through a fake transport that follows the production timing: the capture side delivers whole buffers B late by the input
// latency Lc, the output waits for the bridge's activation fill of 2 B, takes B per callback and presents it one buffer
// later, and each lane's device adds its own latency. It prints one line per case:
//   CASE <rate> <B> <Lc> <dev0> <dev1> <eqL> <ext> <align> <lookaheadMs> <arrival0> <arrival1> <graphLatency>
// The arrival is the speaker frame of the lane's peak minus the impulse's frame. The rules live only in
// e31_lipsync_reference.py.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <deque>
#include <vector>

#include "n60/graph.h"

namespace {
constexpr uint32_t kCh = 2;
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

n60_stage_desc stage(uint32_t kind, uint32_t id, const std::vector<float> &p, uint64_t mask, uint32_t laneA, uint32_t capacity) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = kind;
    s.stageId = id;
    s.laneA = laneA;
    s.laneMask = mask;
    s.params = p.data();
    s.paramCount = static_cast<uint32_t>(p.size());
    s.capacityFrames = capacity;
    return s;
}

void runCase(double rate, uint32_t B, uint32_t Lc, uint32_t dev0, uint32_t align, uint32_t eqL, uint32_t extFrames,
             uint32_t lookaheadMs) {
    const uint32_t dev[kCh] = {dev0, dev0 + align};
    double co[5];
    n60_eq_design_section(0, rate, 1000.0, 3.0, 1.0, co);
    const float sec[5] = {static_cast<float>(co[0]), static_cast<float>(co[1]), static_cast<float>(co[2]),
                          static_cast<float>(co[3]), static_cast<float>(co[4])};
    std::vector<float> taps(2 * eqL + 1);
    if (n60_eq_linear_phase_design(rate, eqL, sec, 1, taps.data(), taps.size(), nullptr) != 1) {
        std::printf("ERROR %.0f design %u\n", rate, eqL);
        return;
    }
    const std::vector<float> extP = {1};
    const std::vector<float> alignP = {static_cast<float>(align)};
    const std::vector<float> protP = {1, 0, 5, 50, static_cast<float>(lookaheadMs), 0, 1};
    const n60_stage_desc stages[] = {
        stage(N60_STAGE_FIR, 1, taps, 3, 0, eqL),
        stage(N60_STAGE_EXTERNAL, 2, extP, 3, 0, extFrames),
        stage(N60_STAGE_LANE_DELAY, 3, alignP, 0, 0, 1024),
        stage(N60_STAGE_PROTECTION, 4, protP, 3, 0, 0),
    };
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = B;
    d.inputChannels = d.outputChannels = kCh;
    d.stages = stages;
    d.stageCount = 4;
    n60_graph *g = nullptr;
    if (n60_graph_build(&d, &g) != N60_STATUS_OK) {
        std::printf("ERROR %.0f build %u\n", rate, B);
        return;
    }
    Ext ext;
    ext.frames = extFrames;
    for (auto &r : ext.ring) r.assign(extFrames, 0.0f);
    n60_graph_set_external_processor(g, extFn, &ext, kCh);

    const uint32_t graphLatency = n60_graph_latency_frames(g);
    const long t0 = 3L * B + 100;
    const uint32_t callbacks = (graphLatency + 8 * B) / B + 4;
    std::deque<float> fifo[kCh];
    bool open = false;
    float bestValue[kCh] = {0, 0};
    long bestAt[kCh] = {-1, -1};
    std::vector<float> in[kCh], out[kCh];
    for (uint32_t c = 0; c < kCh; ++c) {
        in[c].assign(B, 0.0f);
        out[c].assign(B, 0.0f);
    }
    for (uint32_t k = 0; k < callbacks; ++k) {
        // Capture callback at (k + 1) B: the block heard over [k B, (k + 1) B), late by Lc.
        for (uint32_t c = 0; c < kCh; ++c) {
            for (uint32_t j = 0; j < B; ++j) fifo[c].push_back(static_cast<long>(k) * B + j - Lc == t0 ? kAmp : 0.0f);
        }
        // Output callback at the same time: opens at the activation fill, takes one buffer, presented one buffer on.
        if (!open && fifo[0].size() >= 2u * B) open = true;
        if (!open) continue;
        for (uint32_t c = 0; c < kCh; ++c) {
            for (uint32_t j = 0; j < B; ++j) {
                in[c][j] = fifo[c].front();
                fifo[c].pop_front();
            }
        }
        const float *ip[kCh] = {in[0].data(), in[1].data()};
        float *op[kCh] = {out[0].data(), out[1].data()};
        n60_graph_process(g, ip, op, B);
        for (uint32_t c = 0; c < kCh; ++c) {
            for (uint32_t j = 0; j < B; ++j) {
                if (std::fabs(out[c][j]) > bestValue[c]) {
                    bestValue[c] = std::fabs(out[c][j]);
                    bestAt[c] = (static_cast<long>(k) + 2) * B + j + dev[c];
                }
            }
        }
    }
    std::printf("CASE %.0f %u %u %u %u %u %u %u %u %ld %ld %u\n", rate, B, Lc, dev[0], dev[1], eqL, extFrames, align,
                lookaheadMs, bestAt[0] < 0 ? -1 : bestAt[0] - t0, bestAt[1] < 0 ? -1 : bestAt[1] - t0, graphLatency);
    n60_graph_set_external_processor(g, nullptr, nullptr, 0);
    n60_graph_retire(g);
}
}  // namespace

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        for (uint32_t B : {64u, 512u}) {
            runCase(rate, B, 40, 48, 96, 512, 37, 10);
            runCase(rate, B, 0, 0, 0, 256, 1, 0);
        }
    }
    return 0;
}
