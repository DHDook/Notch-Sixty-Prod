// E38 S27 part 4 (G163, G164): which law a rebuild crossfades with. n60_rebuild_options.reserved 2 is linear only where the live
// and the new graph delay every lane alike, and a rebuild that skips over an edit nobody heard still counts that edit's law.
// Every graph here passes a constant 0.5 unchanged, so the law is in the output: linear stays at 0.5, equal-power swells to
// 0.707 in the middle. Eight standard rates.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

namespace {
int failures = 0;
constexpr uint32_t kBlock = 256;
constexpr float kLevel = 0.5f;

void check(bool ok, const char *what, double rate) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.0f\n", what, rate); ++failures; }
}

// A unity gain, then on each lane an impulse `delay[lane]` frames late that declares that delay (0 = no stage).
struct Spec {
    uint32_t delay[2];
    bool extra = false;  // one more unity gain: a different topology with the same programme and delay
};

struct Rig {
    double rate;
    n60_graph *g = nullptr;
    std::vector<float> taps[2];
    n60_stage_desc st[4];

    n60_graph_desc describe(const Spec &s) {
        static const float unity = 1.0f;
        std::memset(st, 0, sizeof st);
        uint32_t n = 0;
        for (uint32_t i = 0; i < (s.extra ? 2u : 1u); ++i) {
            st[n].kind = N60_STAGE_GAIN;
            st[n].stageId = 10 + i;
            st[n].laneA = N60_LANE_ALL;
            st[n].params = &unity;
            st[n].paramCount = 1;
            ++n;
        }
        for (uint32_t l = 0; l < 2; ++l) {
            if (s.delay[l] == 0) continue;
            taps[l].assign(s.delay[l] + 1, 0.0f);
            taps[l][s.delay[l]] = 1.0f;
            st[n].kind = N60_STAGE_FIR;
            st[n].stageId = 20 + l;
            st[n].laneA = l;
            st[n].capacityFrames = s.delay[l];
            st[n].params = taps[l].data();
            st[n].paramCount = (uint32_t)taps[l].size();
            ++n;
        }
        for (uint32_t i = 0; i < n; ++i) st[i].structSize = sizeof st[i];
        n60_graph_desc d;
        std::memset(&d, 0, sizeof d);
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = kBlock;
        d.inputChannels = d.outputChannels = 2;
        d.stages = st;
        d.stageCount = n;
        return d;
    }

    Rig(double r, const Spec &s) : rate(r) {
        const n60_graph_desc d = describe(s);
        check(n60_graph_build(&d, &g) == N60_STATUS_OK, "build", rate);
        settle();
    }
    ~Rig() { n60_graph_retire(g); }

    n60_rebuild_status status() const {
        n60_rebuild_status s;
        std::memset(&s, 0, sizeof s);
        s.structSize = sizeof s;
        n60_graph_get_rebuild_status(g, &s);
        return s;
    }

    void publish(const Spec &s, uint32_t law, float budget = 0.0f) {
        const n60_rebuild_options o = {sizeof(n60_rebuild_options), 20.0f, budget, law};
        check(n60_graph_set_rebuild_options(g, &o) == N60_STATUS_OK, "options", rate);
        const n60_graph_desc d = describe(s);
        check(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish", rate);
    }

    // Renders one block; returns the largest distance from the constant, over both lanes.
    double block() {
        std::vector<float> in(kBlock, kLevel), a(kBlock), b(kBlock);
        const float *ip[2] = {in.data(), in.data()};
        float *op[2] = {a.data(), b.data()};
        check(n60_graph_process(g, ip, op, kBlock) == N60_STATUS_OK, "process", rate);
        double worst = 0;
        for (uint32_t i = 0; i < kBlock; ++i)
            worst = std::max({worst, std::fabs((double)a[i] - kLevel), std::fabs((double)b[i] - kLevel)});
        return worst;
    }

    // Renders until the published rebuild is over, then 5 blocks more.
    double settle() {
        double worst = block();
        for (int guard = 0; status().state != 0 && guard < 100000; ++guard) worst = std::max(worst, block());
        for (int i = 0; i < 5; ++i) worst = std::max(worst, block());
        n60_graph_collect(g);
        return worst;
    }
};

bool linear(double worst) { return worst < 1e-5; }
bool equalPower(double worst) { return worst > 0.2; }  // 0.707 - 0.5 = 0.207

void run(double rate) {
    const uint32_t d = (uint32_t)(rate / 1000.0);
    const Spec plain{{0, 0}}, plainMore{{0, 0}, true}, late{{d, d}}, lateMore{{d, d}, true}, lateLeft{{d, 0}}, lateRight{{0, d}};
    {
        Rig r(rate, plain);
        r.publish(plainMore, 2);
        check(linear(r.settle()), "equal delays fade linearly", rate);
        r.publish(late, 2);
        check(equalPower(r.settle()), "a new delay keeps equal-power", rate);
        r.publish(lateMore, 2);
        check(linear(r.settle()), "equal, non-zero delays fade linearly", rate);
        r.publish(plain, 1);
        check(linear(r.settle()), "law 1 is linear whatever the delays", rate);
        r.publish(plainMore, 0);
        check(equalPower(r.settle()), "law 0 is equal-power whatever the delays", rate);
        const n60_rebuild_options bad = {sizeof(n60_rebuild_options), 20.0f, 0.0f, 3u};
        check(n60_graph_set_rebuild_options(r.g, &bad) == N60_STATUS_BAD_ARGUMENT, "law 3 refused", rate);
    }
    {
        Rig r(rate, lateLeft);
        r.publish(lateRight, 2);
        check(equalPower(r.settle()), "the same total delay on another lane keeps equal-power", rate);
    }
    {   // superseded while pending: the edits merge into one rebuild
        Rig r(rate, plain);
        r.publish(plainMore, 0);
        r.publish(plain, 1);
        check(equalPower(r.settle()), "an unheard equal-power edit counts", rate);
        r.publish(plainMore, 1);
        check(linear(r.settle()), "and no longer once heard", rate);
        r.publish(plain, 1);
        r.publish(plainMore, 2);
        check(linear(r.settle()), "linear then delay-checked, equal delays", rate);
        r.publish(late, 2);
        r.publish(lateMore, 1);
        check(equalPower(r.settle()), "an unheard delay-checked edit compares the graphs that are heard", rate);
        r.publish(plain, 2);
        r.publish(late, 1);
        check(linear(r.settle()), "a delay taken out and put back unheard", rate);
    }
    {   // refused for CPU: the edit after it starts from the graph before it
        Rig r(rate, plain);
        r.publish(plainMore, 0, 1e-6f);
        r.settle();
        check(r.status().lastResult == 2, "refused", rate);
        r.publish(plainMore, 1);
        check(equalPower(r.settle()), "a refused equal-power edit counts", rate);
        r.publish(plain, 1);
        check(linear(r.settle()), "after it was heard", rate);
    }
}
}  // namespace

int main() {
    for (double rate : {44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0}) run(rate);
    if (failures != 0) return 1;
    std::printf("n60core fade law: all checks passed\n");
    return 0;
}
