// E39 S6a: the group start offset estimate on the production satellite path against two simulated device clocks.
// Prints one line per case: rate masterBuffer satelliteBuffer satPpm status leaderStamps memberStamps estimateSeconds reportedSeconds.
// Deterministic: no wall clock, no threads, no randomness.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/clock.h"
#include "sim_clocks.hpp"

namespace {
void run(double rate, uint32_t masterBuf, uint32_t satBuf, double satPpm) {
    n60_satellite_config c{};
    c.structSize = sizeof c;
    c.channels = 1;
    c.masterRate = c.satelliteRate = rate;
    c.masterBufferFrames = masterBuf;
    c.satelliteBufferFrames = satBuf;
    c.flags = N60_CLOCK_SATELLITE_ANCHORED;
    c.anchorLeadFrames = satBuf;
    c.anchorHistoryFrames = masterBuf;
    n60_satellite *s = n60_satellite_create(&c);
    if (s == nullptr) {
        std::printf("%.0f %u %u %.0f 99 0 0 0 0\n", rate, masterBuf, satBuf, satPpm);
        return;
    }
    n60::SimClock master(rate, 0.0, 10.0), sat(rate, satPpm, 10.003);
    std::vector<float> in(masterBuf, 0.2f), out(satBuf);
    n60_satellite_status st{};
    bool armed = false;
    double armedAt = 0.0;
    for (long step = 0; step < 4000000; ++step) {
        if (master.time() <= sat.time()) {
            n60_satellite_push(s, in.data(), masterBuf, master.time());
            master.advance(masterBuf);
        } else {
            n60_satellite_render(s, out.data(), satBuf, sat.time());
            sat.advance(satBuf);
            n60_satellite_status_get(s, &st);
            if (!armed && st.primed && (st.state == N60_CLOCK_STATE_LOCKED || st.state == N60_CLOCK_STATE_BYPASS)) {
                n60_satellite_stamps_arm(s, 1);
                armed = true;
                armedAt = sat.time();
            }
            if (armed && sat.time() - armedAt > 1.5) break;
        }
    }
    std::vector<n60_clock_stamp> a(N60_CLOCK_STAMP_CAPACITY), b(N60_CLOCK_STAMP_CAPACITY);
    uint32_t na = 0, nb = 0;
    n60_satellite_stamps_read(s, a.data(), N60_CLOCK_STAMP_CAPACITY, &na, b.data(), N60_CLOCK_STAMP_CAPACITY, &nb);
    n60_clock_offset_result r;
    const uint32_t status = n60_clock_offset_estimate(a.data(), na, b.data(), nb, rate, 0.0, 0.0, masterBuf / rate, &r);
    std::printf("%.0f %u %u %.0f %u %u %u %.9f %.9f\n", rate, masterBuf, satBuf, satPpm, status, na, nb, r.offsetSeconds,
                n60_satellite_latency_frames(s) / rate);
    n60_satellite_destroy(s);
}
}  // namespace

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        run(rate, 512, 480, 100.0);
        run(rate, 256, 256, 0.0);
    }
    return 0;
}
