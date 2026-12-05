// E37 S6 (G6) reference-lab probe: the DLL and the satellite's follower (lock time, step response) at the eight standard
// rates, on the production n60_satellite object driven by two simulated device clocks (sim_clocks.hpp). No wall clock, no
// threads, no randomness. The oracle (e37_clock_follower_reference.py) knows only the written model in n60/clock.h.
//
// Rows:
//   dll  rate ppm step  settled90 final           : a lone DLL fed exact block times of a clock at `ppm`, stepping by `step`
//                                                   ppm at 100 s; settled90 is the time after the step at which the
//                                                   estimate first covers 90 % of the step; final the estimate at 250 s.
//   lock rate ppm lockSeconds measured losses xruns: a satellite at `ppm` against an exact master; the first LOCKED
//                                                   callback after start, the follower's measured ratio at the end.
//   step rate ppm step settleSeconds overshoot measuredAfter losses xruns maxSlew:
//                                                   the same satellite, its clock stepping by `step` ppm at 30 s after
//                                                   start; settleSeconds is the last time the measured ratio was more
//                                                   than 1 ppm from its final value, overshoot the largest excursion past
//                                                   the final value (ppm), maxSlew the fastest change of the applied
//                                                   ratio in ppm per second (1 s windows).
//   bypass rate seconds state                     : identical clocks; the first BYPASS callback after start.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <vector>

#include "n60/clock.h"
#include "sim_clocks.hpp"

namespace {

constexpr double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
constexpr double kPi = 3.14159265358979323846;
constexpr uint32_t kMasterBuf = 512, kSatBuf = 480;

double ppmOf(double measuredRate, double nominal) { return (measuredRate / nominal - 1.0) * 1e6; }

void dllRow(double rate, double ppm, double step) {
    n60_clock_dll *d = n60_clock_dll_create(rate, 0.0);
    n60::SimClock c(rate, ppm, 1000.0);
    const uint32_t block = 512;
    double settled = -1.0;
    const double stepAt = 100.0, end = 250.0;
    bool stepped = false;
    const double t0 = c.time();
    while (c.time() - t0 < end) {
        const double t = c.time() - t0;
        if (!stepped && t >= stepAt) {
            stepped = true;
            c.setPpm(ppm + step);
        }
        n60_clock_dll_update(d, block, c.time());
        c.advance(block);
        const double est = ppmOf(n60_clock_dll_rate(d), rate);
        if (stepped && settled < 0 && std::fabs(est - ppm) >= 0.9 * std::fabs(step)) settled = t - stepAt;
    }
    std::printf("dll %.0f %.1f %.1f %.4f %.6f\n", rate, ppm, step, settled, ppmOf(n60_clock_dll_rate(d), rate));
    n60_clock_dll_destroy(d);
}

n60_satellite *makeSatellite(double rate) {
    n60_satellite_config c{};
    c.structSize = sizeof c;
    c.channels = 1;
    c.masterRate = rate;
    c.satelliteRate = rate;
    c.masterBufferFrames = kMasterBuf;
    c.satelliteBufferFrames = kSatBuf;
    return n60_satellite_create(&c);
}

struct Trace {
    double lockedAt = -1.0, bypassAt = -1.0;
    std::vector<double> times, measured, applied;
    n60_satellite_status st{};
};

// Master exact, satellite at satPpm (stepping by stepPpm at stepAt seconds when stepAt >= 0), for `seconds`.
Trace runSatellite(double rate, double satPpm, double seconds, double stepAt, double stepPpm) {
    Trace tr;
    n60_satellite *s = makeSatellite(rate);
    n60::SimClock master(rate, 0.0, 5000.0), sat(rate, satPpm, 5000.0 + 0.003);
    std::vector<float> in(kMasterBuf), out(kSatBuf);
    uint64_t index = 0;
    bool stepped = false;
    const double t0 = master.time();
    while (std::min(master.time(), sat.time()) - t0 < seconds) {
        if (master.time() <= sat.time()) {
            for (uint32_t i = 0; i < kMasterBuf; ++i) in[i] = static_cast<float>(0.5 * std::sin(2 * kPi * 997.0 * static_cast<double>(index + i) / rate));
            index += kMasterBuf;
            n60_satellite_push(s, in.data(), kMasterBuf, master.time());
            master.advance(kMasterBuf);
        } else {
            const double t = sat.time() - t0;
            if (stepAt >= 0 && !stepped && t >= stepAt) {
                stepped = true;
                sat.setPpm(satPpm + stepPpm);
            }
            n60_satellite_render(s, out.data(), kSatBuf, sat.time());
            n60_satellite_status q;
            n60_satellite_status_get(s, &q);
            if (q.state == N60_CLOCK_STATE_LOCKED && tr.lockedAt < 0) tr.lockedAt = t;
            if (q.state == N60_CLOCK_STATE_BYPASS && tr.bypassAt < 0) tr.bypassAt = t;
            tr.times.push_back(t);
            tr.measured.push_back(q.measuredPpm);
            tr.applied.push_back(q.ratioPpm);
            sat.advance(kSatBuf);
        }
    }
    n60_satellite_status_get(s, &tr.st);
    n60_satellite_destroy(s);
    return tr;
}

void lockRow(double rate, double ppm) {
    const Trace tr = runSatellite(rate, ppm, 20.0, -1.0, 0.0);
    std::printf("lock %.0f %.1f %.4f %.6f %llu %llu\n", rate, ppm, tr.lockedAt, tr.st.measuredPpm,
                static_cast<unsigned long long>(tr.st.lossCount), static_cast<unsigned long long>(tr.st.overruns + tr.st.underruns));
}

void stepRow(double rate, double ppm, double step) {
    const double stepAt = 30.0, seconds = 80.0;
    const Trace tr = runSatellite(rate, ppm, seconds, stepAt, step);
    const double final = tr.measured.back();
    double settle = 0.0, overshoot = 0.0, maxSlew = 0.0;
    const double dir = step > 0 ? -1.0 : 1.0;  // the measured ratio is minus the satellite's offset, so it moves against the step
    size_t windowStart = 0;
    for (size_t i = 0; i < tr.times.size(); ++i) {
        if (tr.times[i] < stepAt) {
            windowStart = i;
            continue;
        }
        if (std::fabs(tr.measured[i] - final) > 1.0) settle = tr.times[i] - stepAt;
        overshoot = std::max(overshoot, dir * (tr.measured[i] - final));
        while (tr.times[i] - tr.times[windowStart] > 1.0) ++windowStart;
        if (tr.times[i] - tr.times[windowStart] > 0.5)
            maxSlew = std::max(maxSlew, std::fabs(tr.applied[i] - tr.applied[windowStart]) / (tr.times[i] - tr.times[windowStart]));
    }
    std::printf("step %.0f %.1f %.1f %.4f %.4f %.6f %llu %llu %.4f\n", rate, ppm, step, settle, overshoot, final,
                static_cast<unsigned long long>(tr.st.lossCount), static_cast<unsigned long long>(tr.st.overruns + tr.st.underruns), maxSlew);
}

void bypassRow(double rate) {
    const Trace tr = runSatellite(rate, 0.0, 75.0, -1.0, 0.0);
    std::printf("bypass %.0f %.4f %u\n", rate, tr.bypassAt, tr.st.state);
}

}  // namespace

int main() {
    for (double rate : kRates) {
        for (double ppm : {-100.0, 37.0}) dllRow(rate, ppm, 50.0);
        for (double ppm : {-250.0, -100.0, 0.5, 37.0, 250.0}) lockRow(rate, ppm);
        for (double step : {-60.0, 60.0}) stepRow(rate, 40.0, step);
        bypassRow(rate);
    }
    return 0;
}
