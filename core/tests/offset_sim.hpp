// E37 S4a: the offset measurement against simulated devices (shared by test_clock_offset.cpp and the reference-lab probe).
//
// Model. Three free-running device clocks on one virtual host clock (seconds): the master output, the satellite output (at
// satPpm) and the loopback input (at inputPpm). Each output device presents its stream sample n at
//   T(n) = start + n / actualRate + reported + hidden
// where `reported` is the latency Core Audio would report and `hidden` the converter latency it does not. Callbacks run
// `lead` seconds before their block's presentation (safety offset plus buffer) and pass the presentation time as host
// time, as the HAL's output time stamp does. The master callback renders a two-channel graph block (channel 0 the master's
// probe channel, channel 1 the satellite's), runs the probe player over it, keeps channel 0 and pushes channel 1 into an
// anchored n60_satellite; the satellite callback renders it. The loopback input samples both presented streams at its own
// clock through a windowed-sinc reconstruction (the analogue path), plus seeded noise. Deterministic: no wall clock, no
// threads; the only randomness is a seeded generator.
#ifndef N60_TESTS_OFFSET_SIM_HPP
#define N60_TESTS_OFFSET_SIM_HPP

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "n60/clock.h"
#include "n60/measure.h"

namespace offsetsim {

constexpr double kPi = 3.14159265358979323846;

struct Config {
    double masterRate = 48000, satRate = 48000, inputRate = 48000;
    double satPpm = 100, inputPpm = -60;
    uint32_t masterBuf = 512, satBuf = 480;
    double masterSafety = 0.0005, satSafety = 0.0003;  // seconds, part of each callback's lead
    double reportedMaster = 0.0012, reportedSat = 0.0008;
    double hiddenMaster = 0.0004, hiddenSat = 0.0017;
    double satStart = 0.0031;     // the satellite clock's start phase against the master (seconds)
    double inputStart = 0.0007;
    double noiseRms = 3e-5;       // about 30 dB under the -30 dBFS probe's RMS
    uint32_t repeats = 8;
    double compensationSeconds = 0;  // a pure graph delay on the master's probe channel (the compensation under test)
    double relockAt = -1;         // seconds after lock: n60_satellite_relock, then measure after it re-locks
    uint32_t seed = 1;
    bool anchored = true;         // false: the v3 prime (for comparison only)
};

struct Result {
    bool ok = false;
    int32_t status = -100;
    double lockSeconds = 0;
    double addedLatencySeconds = 0;  // n60_satellite_latency_frames / satellite rate
    n60_measure_offset_result offset{};
    double residualSeconds = 0;      // offset - (reported difference including the satellite path)
};

// Windowed-sinc value of a uniformly sampled stream at fractional index x, band-limited to `cutoff` (cycles per sample).
inline double reconstruct(const std::vector<float> &s, double x, double cutoff) {
    const double half = std::ceil(24.0 / (2.0 * cutoff));
    const int64_t lo = static_cast<int64_t>(std::floor(x - half)), hi = static_cast<int64_t>(std::ceil(x + half));
    double sum = 0.0;
    for (int64_t n = std::max<int64_t>(lo, 0); n <= hi && n < static_cast<int64_t>(s.size()); ++n) {
        const double u = x - static_cast<double>(n);
        const double r = u / half;
        if (std::fabs(r) >= 1.0) continue;
        const double a = 2.0 * cutoff * u;
        const double sinc = std::fabs(a) < 1e-12 ? 1.0 : std::sin(kPi * a) / (kPi * a);
        const double w = 0.42 + 0.5 * std::cos(kPi * r) + 0.08 * std::cos(2.0 * kPi * r);  // Blackman
        sum += 2.0 * cutoff * sinc * w * s[static_cast<size_t>(n)];
    }
    return sum;
}

struct Rng {
    uint64_t state;
    explicit Rng(uint32_t seed) : state(0x9E3779B97F4A7C15ull ^ seed) {}
    double uniform() {
        state = state * 6364136223846793005ull + 1442695040888963407ull;
        return static_cast<double>(state >> 11) * (1.0 / 9007199254740992.0);
    }
    double gauss() {
        const double u1 = std::max(uniform(), 1e-300), u2 = uniform();
        return std::sqrt(-2.0 * std::log(u1)) * std::cos(2.0 * kPi * u2);
    }
};

inline std::vector<float> chirp(double rate) {
    n60_measure_chirp_params p;
    n60_measure_offset_chirp_defaults(rate, &p);
    uint64_t n = 0;
    n60_measure_chirp_length(&p, &n);
    std::vector<float> out(n);
    n60_measure_chirp_generate(&p, out.data(), n, &n);
    return out;
}

inline Result run(const Config &c) {
    Result res;
    const double mAct = c.masterRate, sAct = c.satRate * (1.0 + c.satPpm * 1e-6), iAct = c.inputRate * (1.0 + c.inputPpm * 1e-6);
    const double leadM = (c.masterBuf / c.masterRate) + c.masterSafety, leadS = (c.satBuf / c.satRate) + c.satSafety;
    n60_satellite_config sc{};
    sc.structSize = sizeof sc;
    sc.channels = 1;
    sc.masterRate = c.masterRate;
    sc.satelliteRate = c.satRate;
    sc.masterBufferFrames = c.masterBuf;
    sc.satelliteBufferFrames = c.satBuf;
    sc.flags = c.anchored ? N60_CLOCK_SATELLITE_ANCHORED : 0u;
    sc.anchorLeadFrames = static_cast<uint32_t>(std::ceil(leadS * c.masterRate));
    sc.anchorHistoryFrames = static_cast<uint32_t>(std::ceil(leadM * c.masterRate));
    n60_satellite *sat = n60_satellite_create(&sc);
    const std::vector<float> probeSignal = chirp(c.masterRate);
    n60_clock_probe *probe = n60_clock_probe_create(probeSignal.data(), static_cast<uint32_t>(probeSignal.size()));
    if (sat == nullptr || probe == nullptr) {
        n60_satellite_destroy(sat);
        n60_clock_probe_destroy(probe);
        return res;
    }
    n60_clock_probe_set_targets(probe, 0, 1);
    res.addedLatencySeconds = n60_satellite_latency_frames(sat) / c.satRate;

    const double t0 = 1000.0;  // host seconds of the master's first presented frame
    const double tS0 = t0 + c.satStart;
    std::vector<float> masterOut, satOut;  // every presented sample since each device started
    std::vector<float> block(2u * c.masterBuf), push(c.masterBuf), satBlock(c.satBuf);
    uint64_t mBlocks = 0, sBlocks = 0;
    double lockedAt = -1, relockedAt = -1, measureFrom = -1;
    std::vector<uint64_t> probeFrames;  // master graph frames where each measured probe starts
    uint32_t cued = 0;
    bool cuePending = false, relockDone = c.relockAt < 0;
    const double settle = 0.5, spacing = 0.4;
    for (int guard = 0; guard < 400000000; ++guard) {
        const double mPresent = t0 + static_cast<double>(mBlocks * c.masterBuf) / mAct;
        const double sPresent = tS0 + static_cast<double>(sBlocks * c.satBuf) / sAct;
        if (mPresent - leadM <= sPresent - leadS) {
            std::fill(block.begin(), block.end(), 0.0f);
            n60_clock_probe_status st0;
            n60_clock_probe_status_get(probe, &st0);
            n60_clock_probe_render(probe, block.data(), 2, c.masterBuf);
            n60_clock_probe_status st1;
            n60_clock_probe_status_get(probe, &st1);
            if (cuePending && (st1.playing || st1.played > st0.played)) {
                probeFrames.push_back(mBlocks * c.masterBuf);
                cuePending = false;
            }
            for (uint32_t f = 0; f < c.masterBuf; ++f) {
                masterOut.push_back(block[2u * f]);
                push[f] = block[2u * f + 1];
            }
            n60_satellite_push(sat, push.data(), c.masterBuf, mPresent);
            ++mBlocks;
        } else {
            n60_satellite_render(sat, satBlock.data(), c.satBuf, sPresent);
            satOut.insert(satOut.end(), satBlock.begin(), satBlock.end());
            ++sBlocks;
            n60_satellite_status ss;
            n60_satellite_status_get(sat, &ss);
            const double now = sPresent - t0;
            if (ss.state == N60_CLOCK_STATE_LOCKED && lockedAt < 0) lockedAt = now;
            if (lockedAt >= 0 && !relockDone && now >= lockedAt + c.relockAt) {
                n60_satellite_relock(sat);
                relockDone = true;
                relockedAt = now;
            }
            if (relockedAt >= 0 && now > relockedAt + 0.05 && ss.state == N60_CLOCK_STATE_LOCKED && measureFrom < 0)
                measureFrom = now + settle;
            if (relockedAt < 0 && relockDone && lockedAt >= 0 && measureFrom < 0) measureFrom = lockedAt + settle;
            if (measureFrom >= 0 && !cuePending && cued < c.repeats && now >= measureFrom + spacing * cued) {
                n60_clock_probe_cue(probe);
                cuePending = true;
                ++cued;
            }
            if (cued == c.repeats && !cuePending && now >= measureFrom + spacing * c.repeats + 0.2) break;
            if (now > 90.0) break;  // never locked
        }
    }
    n60_satellite_destroy(sat);
    n60_clock_probe_destroy(probe);
    res.lockSeconds = lockedAt;
    if (probeFrames.size() != c.repeats) return res;

    // The loopback input: one window per repeat, starting 50 ms before the master's arrival.
    const double latM = c.reportedMaster + c.hiddenMaster + c.compensationSeconds, latS = c.reportedSat + c.hiddenSat;
    const double cutM = 0.45 * std::min(c.masterRate, c.inputRate) / c.masterRate;
    const double cutS = 0.45 * std::min(c.satRate, c.inputRate) / c.satRate;
    const uint64_t window = static_cast<uint64_t>(std::llround(0.3 * c.inputRate));
    std::vector<float> a(window * c.repeats), b(window * c.repeats);
    Rng rng(c.seed);
    const double tI0 = t0 + c.inputStart;
    for (uint32_t r = 0; r < c.repeats; ++r) {
        const double arrive = t0 + static_cast<double>(probeFrames[r]) / mAct + latM;
        const uint64_t j0 = static_cast<uint64_t>(std::floor((arrive - 0.05 - tI0) * iAct));
        for (uint64_t k = 0; k < window; ++k) {
            const double t = tI0 + static_cast<double>(j0 + k) / iAct;
            const double xm = (t - t0 - latM) * mAct, xs = (t - tS0 - latS) * sAct;
            a[r * window + k] = static_cast<float>(reconstruct(masterOut, xm, cutM) + c.noiseRms * rng.gauss());
            b[r * window + k] = static_cast<float>(reconstruct(satOut, xs, cutS) + c.noiseRms * rng.gauss());
        }
    }
    const std::vector<float> tmpl = chirp(c.inputRate);
    n60_measure_offset_params op;
    n60_measure_offset_defaults(c.inputRate, c.masterRate, &op);
    res.status = n60_measure_offset_estimate(&op, tmpl.data(), tmpl.size(), a.data(), b.data(), window, c.repeats, &res.offset);
    // What the app knows: each device's reported HAL latency and the satellite path's own latency.
    res.residualSeconds = res.offset.offset_seconds - ((c.reportedSat + res.addedLatencySeconds) - c.reportedMaster);
    res.ok = true;
    return res;
}

}  // namespace offsetsim

#endif
