// E38 S54: N60_STAGE_SOURCE_DELAY and N60_STAGE_SOURCE_FRAC_DELAY (ABI v73), the delays that run ahead of ROUTE, at the
// eight standard rates. ROUTE clears its source-only lanes, so a delay on one of them is heard only ahead of it.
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
constexpr uint32_t kChannels = 4;  // sources 0 and 1, outputs 2 and 3

n60_stage_desc stage(uint32_t kind, uint32_t id, uint32_t lane, uint64_t mask, const float *p, uint32_t count, uint32_t capacity = 0) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = kind;
    s.stageId = id;
    s.laneA = lane;
    s.laneMask = mask;
    s.params = p;
    s.paramCount = count;
    s.capacityFrames = capacity;
    return s;
}

n60_graph_desc describe(double rate, const n60_stage_desc *st, uint32_t n) {
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = kBlock;
    d.inputChannels = d.outputChannels = kChannels;
    d.stages = st;
    d.stageCount = n;
    return d;
}

// Output 2 is source 0, output 3 is source 1.
const float *routes() {
    static float p[2 * N60_ROUTE_PARAMS_PER_DEST];
    for (uint32_t i = 0; i < 2 * N60_ROUTE_PARAMS_PER_DEST; ++i) p[i] = (i & 1u) ? 0.0f : -1.0f;
    p[0] = 0.0f; p[1] = 1.0f;
    p[N60_ROUTE_PARAMS_PER_DEST] = 1.0f; p[N60_ROUTE_PARAMS_PER_DEST + 1] = 1.0f;
    return p;
}

using Lanes = std::vector<std::vector<float>>;

Lanes run(n60_graph *g, size_t frames) {
    Lanes in(kChannels, std::vector<float>(frames, 0.0f)), out = in;
    in[0][0] = 0.5f;
    in[1][0] = 0.25f;
    for (size_t off = 0; off < frames; off += kBlock) {
        const float *ip[kChannels];
        float *op[kChannels];
        for (uint32_t c = 0; c < kChannels; ++c) { ip[c] = in[c].data() + off; op[c] = out[c].data() + off; }
        n60_graph_process(g, ip, op, kBlock);
    }
    return out;
}

size_t peakAt(const std::vector<float> &x) {
    size_t best = 0;
    for (size_t i = 1; i < x.size(); ++i) if (std::fabs(x[i]) > std::fabs(x[best])) best = i;
    return best;
}

void testHeard(double rate) {
    const float whole = (float)std::floor(0.003 * rate);
    const float fraction[2] = {40.0f, 0.5f};
    const float after[1] = {7};
    const uint32_t capacity = (uint32_t)(0.01 * rate) + 64;
    const float w[1] = {whole};
    n60_stage_desc st[4] = {stage(N60_STAGE_SOURCE_DELAY, 1, 0, 0, w, 1, capacity),
                            stage(N60_STAGE_SOURCE_FRAC_DELAY, 2, 1, 0, fraction, 2),
                            stage(N60_STAGE_ROUTE, 3, 0, 0xC, routes(), 2 * N60_ROUTE_PARAMS_PER_DEST),
                            stage(N60_STAGE_DELAY, 4, 3, 0, after, 1, capacity)};
    n60_graph_desc d = describe(rate, st, 4);
    n60_graph *g = nullptr;
    check(n60_graph_build(&d, &g) == N60_STATUS_OK, "build", rate);
    if (!g) return;
    const Lanes out = run(g, (size_t)(whole + 2048) / kBlock * kBlock + kBlock);
    check(peakAt(out[2]) == (size_t)whole && std::fabs(out[2][(size_t)whole] - 0.5f) < 1e-6f, "source delay heard on its output", rate);
    const size_t p = peakAt(out[3]);
    check(p >= 47 && p <= 48 && std::fabs(out[3][p]) > 0.1f, "fractional source delay and the output delay add", rate);
    check(peakAt(out[0]) == 0 && out[0][0] == 0.0f && out[1][0] == 0.0f, "source lanes cleared", rate);
    n60_graph_retire(g);

    n60_latency_report report;
    std::memset(&report, 0, sizeof report);
    report.structSize = sizeof report;
    std::vector<n60_stage_latency> entries(4);
    check(n60_graph_describe_latency(&d, entries.data(), 4, nullptr, &report) == N60_STATUS_OK, "describe", rate);
    check(report.laneFrames[0] == 0 && report.laneFrames[1] == 0, "cleared sources report no latency", rate);
    check(report.laneFrames[2] == (uint32_t)whole, "output carries its source's delay", rate);
    check(report.laneFrames[3] >= 47 && report.laneFrames[3] <= 48, "output adds its own delay to the source's", rate);
}

// A new value posted to a source delay moves the output and the reported latency through ROUTE.
void testLive(double rate) {
    const float first[1] = {64};
    n60_stage_desc st[2] = {stage(N60_STAGE_SOURCE_DELAY, 9, 0, 0, first, 1, 256),
                            stage(N60_STAGE_ROUTE, 3, 0, 0xC, routes(), 2 * N60_ROUTE_PARAMS_PER_DEST)};
    n60_graph_desc d = describe(rate, st, 2);
    n60_graph *g = nullptr;
    check(n60_graph_build(&d, &g) == N60_STATUS_OK, "live build", rate);
    if (!g) return;
    check(n60_graph_latency_frames(g) == 64, "latency carried through ROUTE", rate);
    n60_param_record record;
    std::memset(&record, 0, sizeof record);
    record.stageId = 9;
    record.value = 100.0f;
    check(n60_graph_post_params(g, &record, 1) == N60_STATUS_OK, "live source delay accepted", rate);
    run(g, 8192);  // the change crossfades; this impulse falls inside it
    const Lanes out = run(g, 1024);
    check(peakAt(out[2]) == 100, "live source delay heard on its output", rate);
    check(n60_graph_latency_frames(g) == 100, "latency follows the live change", rate);
    n60_graph_retire(g);
}

void testOrder(double rate) {
    static const float one[1] = {4};
    n60_graph *g = nullptr;
    const n60_stage_desc route = stage(N60_STAGE_ROUTE, 1, 0, 0xC, routes(), 2 * N60_ROUTE_PARAMS_PER_DEST);
    for (uint32_t kind : {(uint32_t)N60_STAGE_SOURCE_DELAY, (uint32_t)N60_STAGE_SOURCE_FRAC_DELAY}) {
        const bool fractional = kind == N60_STAGE_SOURCE_FRAC_DELAY;
        static const float half[2] = {4, 0.5f};
        const n60_stage_desc delay = fractional ? stage(kind, 2, 0, 0, half, 2) : stage(kind, 2, 0, 0, one, 1, 16);
        n60_stage_desc first[2] = {delay, route};
        n60_graph_desc ok = describe(rate, first, 2);
        check(n60_graph_build(&ok, &g) == N60_STATUS_OK, "source delay ahead of ROUTE builds", rate);
        if (g) n60_graph_retire(g);
        g = nullptr;
        n60_stage_desc wrong[2] = {route, delay};
        n60_graph_desc d = describe(rate, wrong, 2);
        check(n60_graph_build(&d, &g) == N60_STATUS_BAD_ARGUMENT, "source delay after ROUTE rejected", rate);
    }
    n60_stage_desc early[2] = {stage(N60_STAGE_DELAY, 1, 0, 0, one, 1, 16), route};
    n60_graph_desc d = describe(rate, early, 2);
    check(n60_graph_build(&d, &g) == N60_STATUS_BAD_ARGUMENT, "an ordinary delay still may not precede ROUTE", rate);
}
}  // namespace

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        testHeard(rate);
        testOrder(rate);
        testLive(rate);
    }
    if (failures == 0) std::printf("source delay: ok\n");
    return failures == 0 ? 0 : 1;
}
