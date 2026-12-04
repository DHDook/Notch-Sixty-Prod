// E37 S4a reference-lab probe: the device-offset measurement on the satellite path at each standard rate. Two simulated
// output devices (the satellite at +100 ppm) with a known hidden converter latency each, the anchored satellite path, the
// probe player and a loopback input at 48 kHz (and, second, the input at the rate with the outputs at 48 kHz). Prints one
// row per case: master rate, input rate, the known hidden difference (s), the measured residual (s), the spread (master
// frames) and the estimate status. The oracle (e37_offset_loopback_reference.py) knows only the written model: the
// residual is the hidden difference.
#include <cstdio>

#include "offset_sim.hpp"

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (int pass = 0; pass < 2; ++pass) {
        for (double rate : rates) {
            offsetsim::Config c;
            c.masterRate = c.satRate = pass == 0 ? rate : 48000.0;
            c.inputRate = pass == 0 ? 48000.0 : rate;
            c.hiddenMaster = 0.0002 + 0.0003 * pass;
            c.hiddenSat = 0.0031 - 0.0047 * (rate / 384000.0);  // positive and negative differences
            c.seed = 7 + static_cast<uint32_t>(rate) + pass;
            const offsetsim::Result r = offsetsim::run(c);
            if (!r.ok) return 1;
            std::printf("case %.0f %.0f %.12f %.12f %.6f %d\n", c.masterRate, c.inputRate, c.hiddenSat - c.hiddenMaster,
                        r.residualSeconds, r.offset.spread_master_frames, r.status);
        }
    }
    return 0;
}
