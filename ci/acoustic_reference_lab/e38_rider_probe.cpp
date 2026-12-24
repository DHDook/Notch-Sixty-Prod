// E38 S47 (G180, G183): Dynamic Gain Rider, acoustic reference-lab probe (eight standard rates).
//
// A 1 kHz tone 9 dB over the limiter's -10 dBFS ceiling plays for 8 s with the rider on (target 2 dB, maximum 6 dB), then the
// rider is switched off by a rebuild, as the app does it, while the tone drops to -40 dBFS, which the limiter leaves alone. Then
// the rider is switched every 90 ms over the loud tone. Everything is measured on the output, never through a readback:
//   gain <rate> <speed> <ms> <dB>    output over input of the 20 ms window that begins <ms> after the switch
//   peak <rate> <speed> <dBFS>       largest output sample of the whole run
// E38 S48 (G189): the same again, with the limiter switched off (the rider's own switch stays on) instead of the rider:
//   limoff <rate> <speed> <ms> <dB>  as gain, after the limiter is switched off
//   limin <rate> <speed> <dBFS>      largest output sample while the limiter is in, 40 ms after every quick switch and on
//   limout <rate> <speed> <dBFS>     the same with the limiter out
// Speeds 0, 1, 2 = 3, 10, 30 s. The Python driver holds the independent model and the limits.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const uint32_t kBlock = 441;

struct Player {
    double rate, square = 0;
    n60_graph *g = nullptr;
    uint64_t at = 0;
    float peak = 0, params[19];
    n60_stage_desc stage;
    n60_graph_desc desc;

    Player(double r, int speed) : rate(r) {
        const float p[19] = {1, -10, 1, 100, 5, 0, 1, 0, 6, -3, 0.5f, 0, 0, 0, 1, 2, 6, (float)speed, 0};
        std::memcpy(params, p, sizeof p);
        std::memset(&stage, 0, sizeof stage);
        stage.structSize = sizeof stage;
        stage.kind = N60_STAGE_PROTECTION;
        stage.stageId = 20;
        stage.laneA = N60_LANE_ALL;
        stage.params = params;
        stage.paramCount = 19;
        std::memset(&desc, 0, sizeof desc);
        desc.structSize = sizeof desc;
        desc.abiVersion = N60_GRAPH_ABI_VERSION;
        desc.sampleRate = rate;
        desc.maxBlockFrames = kBlock;
        desc.inputChannels = desc.outputChannels = 2;
        desc.stages = &stage;
        desc.stageCount = 1;
    }
    bool rider(bool on) { return set(14, on); }
    bool limiter(bool on) { return set(0, on); }
    bool set(int index, bool on) {
        params[index] = on ? 1.0f : 0.0f;
        n60_rebuild_options o;
        std::memset(&o, 0, sizeof o);
        o.structSize = sizeof o;
        o.fadeMs = 20;
        o.cpuBudgetPercent = 0;  // as the app: a busy machine must not refuse the change
        o.reserved = 2;
        return n60_graph_set_rebuild_options(g, &o) == N60_STATUS_OK && n60_graph_publish(g, &desc) == N60_STATUS_OK;
    }
    /// Plays `seconds` of the tone; returns the output's RMS over them.
    double play(double seconds, double amplitude) {
        const uint64_t end = at + (uint64_t)std::llround(seconds * rate), begin = at;
        std::vector<float> l(kBlock), r(kBlock);
        square = 0;
        while (at < end) {
            const uint32_t n = (uint32_t)std::min<uint64_t>(kBlock, end - at);
            for (uint32_t i = 0; i < n; ++i)
                l[i] = r[i] = (float)(amplitude * std::sin(2.0 * M_PI * 1000.0 * (double)(at + i) / rate));
            float *io[2] = {l.data(), r.data()};
            n60_graph_process(g, io, io, n);
            for (uint32_t i = 0; i < n; ++i) {
                peak = std::fmax(peak, std::fabs(l[i]));
                square += (double)l[i] * l[i];
            }
            at += n;
        }
        n60_graph_collect(g);
        return std::sqrt(square / (double)(end - begin));
    }
};

int main() {
    const double loud = std::pow(10.0, -1.0 / 20.0), quiet = 0.01;
    for (double rate : kRates) {
        for (int speed = 0; speed < 3; ++speed) {
            Player p(rate, speed);
            if (n60_graph_build(&p.desc, &p.g) != N60_STATUS_OK) return 2;
            p.play(8, loud);
            if (!p.rider(false)) return 3;
            for (int window = 0; window < 200; ++window) {
                const double rms = p.play(0.02, quiet);
                if (window % 5 == 0 && window >= 5)
                    std::printf("gain %.0f %d %d %.9g\n", rate, speed, window * 20, 20 * std::log10(rms * std::sqrt(2.0) / quiet));
            }
            for (int k = 0; k < 20; ++k) {
                if (!p.rider(k % 2 == 0)) return 4;
                p.play(0.09, loud);
            }
            std::printf("peak %.0f %d %.9g\n", rate, speed, 20 * std::log10((double)p.peak));
            n60_graph_retire(p.g);

            Player q(rate, speed);
            if (n60_graph_build(&q.desc, &q.g) != N60_STATUS_OK) return 5;
            q.play(8, loud);
            if (!q.limiter(false)) return 6;
            for (int window = 0; window < 200; ++window) {
                const double rms = q.play(0.02, quiet);
                if (window % 5 == 0 && window >= 5)
                    std::printf("limoff %.0f %d %d %.9g\n", rate, speed, window * 20, 20 * std::log10(rms * std::sqrt(2.0) / quiet));
            }
            float most[2] = {0, 0};
            for (int k = 0; k < 20; ++k) {
                const bool on = k % 2 == 0;
                if (!q.limiter(on)) return 7;
                q.play(0.04, loud);
                q.peak = 0;
                q.play(0.05, loud);
                most[on ? 1 : 0] = std::fmax(most[on ? 1 : 0], q.peak);
            }
            std::printf("limin %.0f %d %.9g\n", rate, speed, 20 * std::log10((double)most[1]));
            std::printf("limout %.0f %d %.9g\n", rate, speed, 20 * std::log10((double)most[0]));
            n60_graph_retire(q.g);
        }
    }
    return 0;
}
