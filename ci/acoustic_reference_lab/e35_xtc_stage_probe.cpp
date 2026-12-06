// E35 S2 reference-lab probe: runs the model-mode crosstalk canceller (speakers at +-30 degrees, 2 m, default beta) through
// the graph's CROSSTALK stage at the eight standard rates and prints the stage's four impulse responses (an impulse on
// lane A, then one on lane B) at strength 1 and at strength 0.5, for the independent oracle in e35_xtc_stage_reference.py.
#include "n60/graph.h"
#include "n60/xtc.h"

#include <cstdio>
#include <cstring>
#include <vector>

static int impulseResponses(double fs, const std::vector<float> &params, uint32_t frames, std::vector<float> out[4]) {
    n60_stage_desc st;
    std::memset(&st, 0, sizeof st);
    st.structSize = sizeof st;
    st.kind = N60_STAGE_CROSSTALK;
    st.stageId = 1;
    st.laneA = 0;
    st.laneB = 1;
    st.params = params.data();
    st.paramCount = static_cast<uint32_t>(params.size());
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = fs;
    d.maxBlockFrames = 1024;
    d.inputChannels = d.outputChannels = 2;
    d.stages = &st;
    d.stageCount = 1;
    for (uint32_t src = 0; src < 2; ++src) {
        n60_graph *g = nullptr;
        if (n60_graph_build(&d, &g) != N60_STATUS_OK) return 1;
        std::vector<float> in[2] = {std::vector<float>(frames, 0.0f), std::vector<float>(frames, 0.0f)};
        in[src][0] = 1.0f;
        // out[0] speaker A from input A, out[1] A from B, out[2] B from A, out[3] B from B.
        std::vector<float> &oa = out[src], &ob = out[2 + src];
        oa.assign(frames, 0.0f);
        ob.assign(frames, 0.0f);
        for (uint32_t pos = 0; pos < frames; pos += 1024) {
            const uint32_t n = frames - pos < 1024 ? frames - pos : 1024;
            const float *ip[2] = {in[0].data() + pos, in[1].data() + pos};
            float *op[2] = {oa.data() + pos, ob.data() + pos};
            if (n60_graph_process(g, ip, op, n) != N60_STATUS_OK) return 2;
        }
        n60_graph_retire(g);
    }
    return 0;
}

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double fs : rates) {
        n60_xtc_options o;
        n60_xtc_geometry g;
        if (n60_xtc_defaults(fs, &o) != N60_XTC_OK) return 3;
        if (n60_xtc_geometry_symmetric(30.0, 2.0, &g) != N60_XTC_OK) return 4;
        const uint32_t T = o.tap_count;
        std::vector<float> f(4u * T);
        n60_xtc_info info;
        info.struct_size = sizeof info;
        if (n60_xtc_design_model(&o, &g, f.data(), f.size(), &info) != N60_XTC_OK) return 5;
        const uint32_t frames = T + 256 + info.latency_frames + 512;
        for (float strength : {1.0f, 0.5f}) {
            std::vector<float> p = {static_cast<float>(T), static_cast<float>(info.latency_frames), strength,
                                    static_cast<float>(info.headroom_db)};
            p.insert(p.end(), f.begin(), f.end());
            std::vector<float> ir[4];
            if (impulseResponses(fs, p, frames, ir) != 0) return 6;
            std::printf("RATE %.0f %u %u %.3f\n", fs, frames, info.latency_frames, strength);
            for (uint32_t i = 0; i < frames; ++i) std::printf("%.9g %.9g %.9g %.9g\n", ir[0][i], ir[1][i], ir[2][i], ir[3][i]);
        }
    }
    return 0;
}
