// E38 S50: the control thread may collect a retired graph the moment it can, also in the middle of the block that makes the
// change. By then every reader must find the new live graph. The hook (graph_debug.hpp) stands for that control thread: it
// collects and reads right there, for a change without a fade, with one, and for one that is refused, at the eight rates.
// Run it under AddressSanitizer as well: a reader that finds the old graph then reads freed memory.
#include <cstdio>
#include <cstring>
#include <vector>

#include "graph_debug.hpp"
#include "n60/graph.h"

namespace {

constexpr uint32_t kBlock = 256, kChannels = 2, kMeterIn = 2, kProtection = 20, kMeterOut = 31;
int failures = 0;

void check(bool ok, const char *what, double rate, uint32_t kind) {
    if (ok) return;
    std::fprintf(stderr, "FAIL %s, %.0f Hz, kind %u\n", what, rate, kind);
    ++failures;
}

struct Seen {
    n60_graph *graph;
    uint32_t calls = 0, stillLive = 0, freed = 0, failedReads = 0;
    uint64_t liveEpoch = 0;
};

void readAll(Seen &s) {
    float peak = 0, rms = 0;
    uint64_t overs = 0, inOvers = 0;
    s.failedReads += n60_graph_read_meter(s.graph, kMeterOut, 0, &peak, &rms) != N60_STATUS_OK;
    s.failedReads += n60_graph_read_over_range(s.graph, kMeterOut, 0, &overs) != N60_STATUS_OK;
    n60_dynamics_readback d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    s.failedReads += n60_graph_read_dynamics(s.graph, kProtection, 0, &d) != N60_STATUS_OK;
    s.failedReads += n60_graph_read_input_overs(s.graph, kMeterIn, 0, &inOvers) != N60_STATUS_OK;
    // These stages are not in the graph; the calls look for them in the live one all the same.
    uint32_t shed = 0;
    (void)n60_graph_read_shed(s.graph, 77, &shed);
    n60_upmix_readback u;
    std::memset(&u, 0, sizeof u);
    u.structSize = sizeof u;
    (void)n60_graph_read_upmix(s.graph, 78, &u);
}

void onRetired(void *context, uint32_t stillLive) {
    Seen &s = *static_cast<Seen *>(context);
    ++s.calls;
    s.stillLive += stillLive;
    s.freed += n60_graph_collect(s.graph);
    n60_graph_stats st;
    n60_graph_get_stats(s.graph, &st);
    s.liveEpoch = st.liveEpoch;
    readAll(s);
}

n60_stage_desc stage(uint32_t kind, uint32_t id, uint32_t lane, uint64_t mask, const float *params, uint32_t count) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = kind;
    s.stageId = id;
    s.laneA = lane;
    s.laneMask = mask;
    s.params = params;
    s.paramCount = count;
    return s;
}

void run(double rate, uint32_t kind) {
    enum { atOnce, faded, refused };
    const float on[7] = {1, -1, 20, 50, 1, 0, 1}, inputOvers[2] = {1, 1};
    const n60_stage_desc stages[3] = {stage(N60_STAGE_METER_IN, kMeterIn, N60_LANE_ALL, 0, inputOvers, 2),
                                      stage(N60_STAGE_PROTECTION, kProtection, 0, 1, on, 7),
                                      stage(N60_STAGE_FINAL_METER, kMeterOut, N60_LANE_ALL, 0, nullptr, 0)};
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = kBlock;
    d.inputChannels = d.outputChannels = kChannels;
    d.stages = stages;
    d.stageCount = 3;
    n60_graph *g = nullptr;
    check(n60_graph_build(&d, &g) == N60_STATUS_OK && g != nullptr, "build", rate, kind);
    if (g == nullptr) return;
    n60_rebuild_options o;
    std::memset(&o, 0, sizeof o);
    o.structSize = sizeof o;
    o.fadeMs = kind == atOnce ? 0.0f : 5.0f;
    o.cpuBudgetPercent = kind == refused ? 1e-6f : 0.0f;
    check(n60_graph_set_rebuild_options(g, &o) == N60_STATUS_OK, "options", rate, kind);
    std::vector<float> loud(kBlock, 1.5f), quiet(kBlock, 0.1f), a(kBlock), b(kBlock);
    float *out[kChannels] = {a.data(), b.data()};
    const auto play = [&](std::vector<float> &x) {
        const float *in[kChannels] = {quiet.data(), quiet.data()};
        in[0] = x.data();
        n60_graph_process(g, in, out, kBlock);
    };
    Seen s{g};
    n60_graph_debug_set_retired_hook(g, onRetired, &s);
    play(quiet);
    play(loud);  // on the input meter's lane: its running total must come through every change
    play(quiet);  // the tail of the meter's oversampler still counts here
    uint64_t before = 0, after = 0;
    check(n60_graph_read_input_overs(g, kMeterIn, 0, &before) == N60_STATUS_OK && before >= kBlock, "input overs", rate, kind);
    check(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish", rate, kind);
    n60_graph_stats st;
    n60_graph_get_stats(g, &st);
    const uint64_t published = st.publishedEpoch, was = st.liveEpoch;
    for (uint32_t k = 0; k < static_cast<uint32_t>(rate * 0.05) / kBlock + 8; ++k) play(quiet);
    check(s.calls == 1 && s.freed == 1, "one graph retired and collected at once", rate, kind);
    check(s.stillLive == 0, "the graph handed over is no longer the live one", rate, kind);
    check(s.liveEpoch == (kind == refused ? was : published), "the live epoch at that moment", rate, kind);
    check(s.failedReads == 0, "every read works at that moment", rate, kind);
    check(n60_graph_read_input_overs(g, kMeterIn, 0, &after) == N60_STATUS_OK && after == before, "input overs afterwards", rate, kind);
    n60_graph_debug_set_retired_hook(g, nullptr, nullptr);
    n60_graph_retire(g);
}

}  // namespace

int main() {
    for (const double rate : {44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0}) {
        for (uint32_t kind = 0; kind < 3; ++kind) run(rate, kind);
    }
    if (failures == 0) std::printf("n60core retire order: ok\n");
    return failures == 0 ? 0 : 1;
}
