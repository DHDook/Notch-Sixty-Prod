// E38 G165: volume 0, mute and full balance, acoustic reference-lab probe (eight standard rates).
//
// A 1 kHz tone (0.25 peak, the same on both sides) plays through one OUTPUT_GAIN stage per side, the stages that carry
// volume times mute times balance. The graph starts at 0 and takes a live edit every 50 ms:
//   step 0 start at 0,0   1 volume up   2 volume 0   3 volume up (unmute)   4 full balance left   5 full right   6 0,0
// Lines:
//   row <rate> <step> <n> <left> <right> <in>     n = samples after the edit, every 0.1 ms for 8 ms and one late sample
//   settled <rate> <step> <peak left> <peak right>    peak over the last 40 ms of the step
// The Python driver holds the independent model and the limits.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const float kGains[7][2] = {{0, 0}, {0.35f, 0.35f}, {0, 0}, {0.35f, 0.35f}, {0.35f, 0}, {0, 0.35f}, {0, 0}};

int main() {
    for (double rate : kRates) {
        n60_stage_desc s[2];
        std::memset(s, 0, sizeof s);
        for (uint32_t side = 0; side < 2; ++side) {
            s[side].structSize = sizeof s[side];
            s[side].kind = N60_STAGE_OUTPUT_GAIN;
            s[side].stageId = 5 + side;
            s[side].laneA = s[side].laneB = side;
            s[side].params = &kGains[0][side];
            s[side].paramCount = 1;
        }
        n60_graph_desc d;
        std::memset(&d, 0, sizeof d);
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = 256;
        d.inputChannels = d.outputChannels = 2;
        d.stages = s;
        d.stageCount = 2;
        n60_graph *g = nullptr;
        if (n60_graph_build(&d, &g) != N60_STATUS_OK) return 2;
        const size_t step = ((size_t)(rate * 0.05) / 256 + 1) * 256, total = step * 7;
        std::vector<float> in(total), left(total), right(total);
        for (size_t i = 0; i < total; ++i) in[i] = (float)(0.25 * std::sin(2.0 * M_PI * 1000.0 * (double)i / rate));
        for (size_t at = 0; at < total; at += 256) {
            if (at > 0 && at % step == 0) {
                const float *to = kGains[at / step];
                const n60_param_record edit[2] = {{5, 0, to[0], 0}, {6, 0, to[1], 0}};
                if (n60_graph_post_params(g, edit, 2) != N60_STATUS_OK) return 3;
            }
            const float *ip[2] = {in.data() + at, in.data() + at};
            float *op[2] = {left.data() + at, right.data() + at};
            n60_graph_process(g, ip, op, 256);
        }
        n60_graph_retire(g);
        for (size_t k = 0; k < 7; ++k) {
            for (int m = 0; m <= 81; ++m) {
                const size_t n = m == 81 ? step - 1 : (size_t)std::lround(rate * 0.0001 * m), i = k * step + n;
                std::printf("row %.0f %zu %zu %.9g %.9g %.9g\n", rate, k, n, (double)left[i], (double)right[i], (double)in[i]);
            }
            float peak[2] = {0, 0};
            for (size_t i = (k + 1) * step - (size_t)(rate * 0.04); i < (k + 1) * step; ++i) {
                peak[0] = std::max(peak[0], std::fabs(left[i]));
                peak[1] = std::max(peak[1], std::fabs(right[i]));
            }
            std::printf("settled %.0f %zu %.9g %.9g\n", rate, k, (double)peak[0], (double)peak[1]);
        }
    }
    return 0;
}
