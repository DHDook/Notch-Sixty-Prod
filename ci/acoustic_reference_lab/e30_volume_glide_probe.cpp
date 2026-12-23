// E30 S5: volume glide, acoustic reference-lab probe (eight standard rates).
//
// A 1 kHz tone at 0.5 plays through n60_host_process (a two-lane graph without stages) in 512-frame blocks. At the first
// block after 100 ms the output gain is asked to go from 1 to 0.1, as a volume key would, and the bridge's own calls carry
// it (n60_host_ramp_follow once per block). Lines, one per frame of 400 ms:
//   <rate> <change_frame> <sample>
// The Python driver holds the independent model and limits.
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"
#include "n60/host.h"

int main() {
    for (double rate : {44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0}) {
        n60_graph_desc d;
        std::memset(&d, 0, sizeof d);
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = 512;
        d.inputChannels = d.outputChannels = 2;
        n60_graph *g = nullptr;
        if (n60_graph_build(&d, &g) != N60_STATUS_OK || g == nullptr) return 2;
        n60_host host;
        n60_host_init(&host, rate, 512);
        n60_host_ramp ramp;
        n60_host_ramp_set(&ramp, 1.0f);
        const size_t total = static_cast<size_t>(rate * 0.4);
        const size_t change = (static_cast<size_t>(rate * 0.1) / 512 + 1) * 512;
        for (size_t at = 0; at + 512 <= total; at += 512) {
            float in[512], l[512], r[512];
            for (size_t i = 0; i < 512; ++i) in[i] = static_cast<float>(0.5 * std::sin(2 * M_PI * 1000 * static_cast<double>(at + i) / rate));
            const float *ip[2] = {in, in};
            float *op[2] = {l, r};
            n60_host_ramp_follow(&ramp, at >= change ? 0.1f : 1.0f, n60_host_gain_ramp_frames(rate));
            n60_host_gain gain;
            std::memset(&gain, 0, sizeof gain);
            gain.master = 1.0f;
            gain.underrunFade = 1.0f;
            gain.masterRamp = &ramp;
            n60_host_block hb;
            std::memset(&hb, 0, sizeof hb);
            hb.structSize = sizeof hb;
            hb.frames = 512;
            hb.lanes = hb.outputLanes = 2;
            hb.in = ip;
            hb.out = op;
            hb.gain = &gain;
            if (n60_host_process(&host, g, &hb) != N60_STATUS_OK) return 3;
            for (int i = 0; i < 512; ++i) std::printf("%.0f %zu %.9g\n", rate, change, static_cast<double>(l[i]));
        }
        n60_graph_retire(g);
    }
    return 0;
}
