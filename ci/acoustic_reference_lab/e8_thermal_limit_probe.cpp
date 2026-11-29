// E8 S16 part 5 (G17): acoustic reference lab, probe half. Drives one N60_STAGE_THERMAL_LIMIT lane with a steady sine
// 10 dB over the level at each standard rate and prints the settled output level and the gain ripple. The Python half
// checks the numbers against the closed-form model of a one-pole mean-square window.
// Output: "CASE <rate> <hz> <tauMs> <settledRmsDb> <rippleDb>".
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

namespace {
const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
const double kPi = 3.14159265358979323846;
const uint32_t kBlock = 1024;
const float kLevelDb = -20.0f;
const double kInputRmsDb = -10.0;
const double kSeconds = 10.0;

n60_graph *build(double rate, float tauMs) {
    float p[2] = {kLevelDb, tauMs};
    n60_stage_desc st;
    std::memset(&st, 0, sizeof st);
    st.structSize = sizeof st;
    st.kind = N60_STAGE_THERMAL_LIMIT;
    st.stageId = 7;
    st.params = p;
    st.paramCount = 2;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = kBlock;
    d.inputChannels = d.outputChannels = 1;
    d.stages = &st;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    return n60_graph_build(&d, &g) == N60_STATUS_OK ? g : nullptr;
}
}  // namespace

int main() {
    for (double rate : kRates) {
        for (double hz : {20.0, 40.0, 1000.0}) {
            for (float tau : {100.0f, 2000.0f}) {
                n60_graph *g = build(rate, tau);
                if (!g) return 2;
                const size_t n = (size_t)(kSeconds * rate);
                const double amp = std::pow(10.0, kInputRmsDb / 20.0) * std::sqrt(2.0);
                std::vector<float> in(n), out(n), a(kBlock), b(kBlock);
                for (size_t i = 0; i < n; i++) in[i] = (float)(amp * std::sin(2.0 * kPi * hz * (double)i / rate));
                for (size_t pos = 0; pos < n; pos += kBlock) {
                    const uint32_t m = (uint32_t)std::min<size_t>(kBlock, n - pos);
                    std::copy(in.begin() + (long)pos, in.begin() + (long)(pos + m), a.begin());
                    const float *ip = a.data();
                    float *op = b.data();
                    n60_graph_process(g, &ip, &op, m);
                    std::copy(b.begin(), b.begin() + m, out.begin() + (long)(pos));
                }
                // Settled level over the last whole number of periods of the final 2 s; gain extremes where |in| is large.
                const size_t from = (size_t)((kSeconds - 2.0) * rate);
                const size_t periodFrames = (size_t)std::llround(rate / hz);
                const size_t span = std::max<size_t>(1, ((n - from) / periodFrames)) * periodFrames;
                double acc = 0;
                for (size_t i = n - span; i < n; i++) acc += (double)out[i] * out[i];
                const double settled = 10.0 * std::log10(acc / (double)span + 1e-30);
                double gmin = 1e9, gmax = 0;
                for (size_t i = from; i < n; i++) {
                    if (std::fabs(in[i]) < 0.15f) continue;
                    const double gn = (double)out[i] / (double)in[i];
                    gmin = std::min(gmin, gn);
                    gmax = std::max(gmax, gn);
                }
                std::printf("CASE %.0f %.0f %.0f %.4f %.4f\n", rate, hz, (double)tau, settled, 20.0 * std::log10(gmax / gmin));
                n60_graph_retire(g);
            }
        }
    }
    return 0;
}
