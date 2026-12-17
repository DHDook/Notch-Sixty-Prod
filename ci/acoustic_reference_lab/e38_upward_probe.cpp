// E38 S32: upward compressor, acoustic reference-lab probe (eight standard rates).
//
// A 1 kHz square wave (|x| constant, so the peak detector is exact and the gain is out / in) goes through the core
// compressor stage in upward mode (threshold -30 dBFS, ratio 2, knee 6 dB, max boost 10 dB, floor -60 dBFS, attack 1 ms,
// release 20 ms, Mix 100 or 50). One line per case:
//   static <rate> <mix> <level_db> <gain_db>      settled gain at a level, levels -90..0 in 3 dB steps
//   step   <rate> <mix> <t_ms> <gain_db>          the gain t ms after the level falls from -10 to -50 dBFS
// The Python driver holds the independent model and limits.
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

static double gainAt(const std::vector<float> &out, const std::vector<float> &in, size_t i) {
    return 20.0 * std::log10(std::fabs((double)out[i]) / std::fabs((double)in[i]));
}

static bool render(double rate, float mix, const std::vector<float> &in, std::vector<float> &out) {
    float p[20] = {-30, 2, 6, 1, 20, 0, 0, 0, 0, 0, mix, 100, 0, 20, 0, 0, 0, 1, 10, -60};
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = N60_STAGE_COMPRESSOR;
    s.stageId = 5;
    s.laneA = N60_LANE_ALL;
    s.params = p;
    s.paramCount = 20;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 4096;
    d.inputChannels = d.outputChannels = 1;
    d.stages = &s;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    if (n60_graph_build(&d, &g) != N60_STATUS_OK) return false;
    out.assign(in.size(), 0.0f);
    for (size_t off = 0; off < in.size(); off += 256) {
        const uint32_t m = (uint32_t)std::min<size_t>(256, in.size() - off);
        const float *ip = in.data() + off;
        float *op = out.data() + off;
        n60_graph_process(g, &ip, &op, m);
    }
    n60_graph_retire(g);
    return true;
}

static void square(std::vector<float> &v, double rate, double db, size_t from, size_t to) {
    const float a = (float)std::pow(10.0, db / 20.0);
    for (size_t i = from; i < to; ++i) v[i] = std::sin(2.0 * M_PI * 1000.0 * (double)i / rate) >= 0 ? a : -a;
}

int main() {
    for (double rate : kRates) {
        for (int mix : {100, 50}) {
            const size_t seg = (size_t)(0.3 * rate);
            for (int level = -90; level <= 0; level += 3) {
                std::vector<float> in(seg), out;
                square(in, rate, level, 0, seg);
                if (!render(rate, (float)mix, in, out)) return 2;
                std::printf("static %.0f %d %d %.6f\n", rate, mix, level, gainAt(out, in, seg - 1));
            }
            const size_t n = (size_t)(0.5 * rate), S = (size_t)(0.1 * rate);
            std::vector<float> in(n), out;
            square(in, rate, -10, 0, S);
            square(in, rate, -50, S, n);
            if (!render(rate, (float)mix, in, out)) return 2;
            for (int ms : {1, 10, 20, 40, 80, 160}) {
                // A square wave has zero crossings; take the nearest sample with a large |x|.
                size_t i = S + (size_t)(ms * 1e-3 * rate);
                while (std::fabs(in[i]) < 1e-6f) ++i;
                std::printf("step %.0f %d %d %.6f\n", rate, mix, ms, gainAt(out, in, i));
            }
        }
    }
    return 0;
}
