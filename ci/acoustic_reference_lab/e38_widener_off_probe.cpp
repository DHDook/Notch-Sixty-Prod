// E38 S27 part 3 (G160): widener switched off, acoustic reference-lab probe (eight standard rates).
//
// A pure side tone (left = -right, 0.25 peak) at 60, 400 or 6000 Hz plays through the core IMAGE stage with the widener on
// (corners 200 and 4000 Hz) for 500 ms, then the widener is switched off by a live parameter edit. One line per sample point:
//   row <rate> <hz> <case> <n> <out> <in>     n = samples after the switch (-1 is the last sample with the widener on)
//   parked <rate> <hz> <case> <n>             samples after the switch from which the output equals the input exactly
// Cases: 0 = widths 0 (mono low band), 2, 2; 1 = widths 0.5, 1.5, 1.2. The Python driver holds the independent model and limits.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const float kCases[2][8] = {{0, 1, 1, 200, 4000, 0, 2, 2}, {0, 1, 0, 200, 4000, 0.5f, 1.5f, 1.2f}};

int main() {
    for (double rate : kRates) {
        for (int hz : {60, 400, 6000}) {
            for (int c = 0; c < 2; ++c) {
                n60_stage_desc s;
                std::memset(&s, 0, sizeof s);
                s.structSize = sizeof s;
                s.kind = N60_STAGE_IMAGE;
                s.stageId = 5;
                s.laneA = 0;
                s.laneB = 1;
                s.params = kCases[c];
                s.paramCount = 8;
                n60_graph_desc d;
                std::memset(&d, 0, sizeof d);
                d.structSize = sizeof d;
                d.abiVersion = N60_GRAPH_ABI_VERSION;
                d.sampleRate = rate;
                d.maxBlockFrames = 256;
                d.inputChannels = d.outputChannels = 2;
                d.stages = &s;
                d.stageCount = 1;
                n60_graph *g = nullptr;
                if (n60_graph_build(&d, &g) != N60_STATUS_OK) return 2;
                const size_t offAt = (size_t)(rate * 0.5) / 256 * 256;
                const size_t total = offAt + (size_t)(rate * 0.2);
                std::vector<float> l(total), r(total), ol(total), orr(total);
                for (size_t i = 0; i < total; ++i) {
                    l[i] = (float)(0.25 * std::sin(2.0 * M_PI * hz * (double)i / rate));
                    r[i] = -l[i];
                }
                for (size_t at = 0; at < total; at += 256) {
                    if (at == offAt) {
                        const n60_param_record off = {5, 1, 0.0f, 0};
                        if (n60_graph_post_params(g, &off, 1) != N60_STATUS_OK) return 3;
                    }
                    const float *ip[2] = {l.data() + at, r.data() + at};
                    float *op[2] = {ol.data() + at, orr.data() + at};
                    n60_graph_process(g, ip, op, (uint32_t)std::min<size_t>(256, total - at));
                }
                n60_graph_retire(g);
                for (int k = 0; k <= 400; ++k) {  // every 0.1 ms for 40 ms
                    const long n = k == 0 ? -1 : std::lround(rate * 0.0001 * k);
                    const size_t i = (size_t)((long)offAt + n);
                    std::printf("row %.0f %d %d %ld %.9g %.9g\n", rate, hz, c, n, (double)ol[i], (double)l[i]);
                }
                size_t last = offAt;
                for (size_t i = offAt; i < total; ++i)
                    if (ol[i] != l[i] || orr[i] != r[i]) last = i + 1;
                std::printf("parked %.0f %d %d %zu %zu\n", rate, hz, c, last - offAt, offAt);
            }
        }
    }
    return 0;
}
