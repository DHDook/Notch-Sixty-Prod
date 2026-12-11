// E31 S7 part 2 (G21, G22): what the lip-sync total's input side and satellite entries must count, measured against the
// two rate converters the capture-to-output bridges use and the anchored satellite path.
//
// Production timing model. The tap's capture IOProc delivers ob frames at the tap rate (period ob/in) and the output IOProc
// renders ob frames at the device rate (period ob/out); the two are not phase-locked, so each pair is swept over several
// output phases and impulse positions in the capture block. A unit impulse is placed at a known capture frame; its delay runs from the instant it was sampled to the
// output frame where it peaks, without the output buffer (the total counts that on its own line). It holds the wait for
// its capture block to fill (the capture side of the total) and the bridge queue. Deterministic: no wall clock, no
// threads, no randomness.
//   - clock core, program mode (e37.clock-sync on): every delay lies in [target, target + block], and the mean over the
//     samples is target + half the shorter of the capture and output periods, within 2 ms (the trim holds the fill a
//     little above the target when upsampling: under 1.9 ms at 44.1 -> 384 kHz with 512-frame buffers). So the total
//     counts the capture block whole and the queue as target - (block - shorter / 2) (`SignalPathInputBuffering.make`,
//     G21). The resampler kernel adds nothing beyond the fill.
//   - legacy adaptive SRC (e37.clock-sync off): after its start-up settling (about five minutes, G29) the mean delay
//     follows the same rule within 3 ms at 44.1 -> 48, 384 -> 48 and 48 -> 96 kHz. At extreme upsampling (44.1 -> 384
//     kHz) its fill settles about 7 ms above its small target; that path retires with the legacy SRC (G29).
//   - anchored satellite: n60_satellite_latency_frames grows by exactly the satellite's lead (its I/O buffer and safety
//     offset), so the E37 map entry already counts the satellite's own buffer (G22).
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

#include "n60/adaptive_sample_rate.h"
#include "n60/clock.h"

static int failures = 0;
#define CHECK(cond, ...)                                                                                              \
    do {                                                                                                              \
        if (!(cond)) {                                                                                                \
            ++failures;                                                                                               \
            std::printf("FAIL %s:%d: ", __FILE__, __LINE__);                                                          \
            std::printf(__VA_ARGS__);                                                                                 \
            std::printf("\n");                                                                                        \
        }                                                                                                             \
    } while (0)

namespace {
const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
constexpr uint32_t kBlock = 512;            // both IOProcs' buffer size (the aggregate runs them at the output's)
constexpr double kClockImpulseAt = 10.0;    // seconds; the clock core holds its target from the first primed block
constexpr double kLegacyImpulseAt = 400.0;  // seconds; after the legacy SRC's start-up settling (G29)
// Seconds rendered after the impulse. Every delay measured is under 0.1 s (the target plus a block at 44.1 kHz is
// about 35 ms), so a quarter second holds the peak with room to spare (E21 S15 part 3h: it was one second).
constexpr double kTailSeconds = 0.25;

// The legacy target and gate. Keep in step with `target64` / `activation64` in CoreAudioTransportSession and
// CoreAudioNChannelTransportSession (the bridge sizing the published `startupGateTargetFrames` comes from).
uint32_t legacyTarget(double in, double out, uint32_t ob) {
    const uint32_t ipb = static_cast<uint32_t>(std::ceil(ob * in / out));
    return std::max<uint32_t>(256, ipb * 3 + (N60_ADAPTIVE_SRC_DEFAULT_TAPS / 2) * 2);
}

// One impulse through the bridge at one output phase (a fraction of the output period) and one position in its capture
// block (a fraction of the block). Returns the delay in input frames (negative when the impulse was not found) and the
// target the session would publish.
double measure(double in, double out, bool clock, double phaseFraction, double positionFraction, uint32_t &target) {
    const uint32_t ob = kBlock;
    n60_satellite *sat = nullptr;
    N60AdaptiveSRC *src = nullptr;
    uint64_t activation = 0;
    if (clock) {
        uint32_t cap = 0;
        if (n60_clock_ring_sizing(in, out, ob, ob, 0, 0, &cap, &target) == 0) return -1;
        n60_satellite_config c{};
        c.structSize = sizeof c;
        c.channels = 1;
        c.masterRate = in;
        c.satelliteRate = out;
        c.masterBufferFrames = ob;
        c.satelliteBufferFrames = ob;
        c.flags = N60_CLOCK_FOLLOW_PROGRAM;
        sat = n60_satellite_create(&c);
        if (sat == nullptr) return -1;
        activation = ob;  // the bridge gate opens on the first full block of real input
    } else {
        target = legacyTarget(in, out, ob);
        src = N60AdaptiveSRCCreate(N60AdaptiveSRCConfigurationMakeDefault(in, out, 1, 1u << 17, target));
        if (src == nullptr) return -1;
        activation = static_cast<uint64_t>(target) + static_cast<uint64_t>(std::ceil(ob * in / out)) +
                     N60_ADAPTIVE_SRC_DEFAULT_TAPS / 2;
    }
    const double impulseAt = clock ? kClockImpulseAt : kLegacyImpulseAt;
    const double capturePeriod = ob / in, outputPeriod = ob / out, phase = phaseFraction * outputPeriod;
    const int64_t impulseFrame = static_cast<int64_t>(in * impulseAt / ob) * ob + static_cast<int64_t>(positionFraction * ob);
    std::vector<float> capture(ob), output(ob);
    int64_t k = 0, j = 0;
    uint64_t pushed = 0;
    bool open = false;
    double peak = 0, peakAt = 0;
    for (;;) {
        const double tc = (k + 1) * capturePeriod;          // capture block k is sampled over [k, k+1) periods
        const double to = (j + 1) * outputPeriod + phase;   // output callback j
        if (tc > impulseAt + kTailSeconds && to > impulseAt + kTailSeconds) break;
        if (tc <= to) {
            for (uint32_t i = 0; i < ob; ++i) capture[i] = (k * static_cast<int64_t>(ob) + i == impulseFrame) ? 1.0f : 0.0f;
            if (clock)
                n60_satellite_push(sat, capture.data(), ob, tc);
            else
                N60AdaptiveSRCPushInterleaved(src, capture.data(), ob);
            pushed += ob;
            ++k;
            if (pushed >= activation) open = true;
        } else {
            if (open) {
                if (clock) {
                    n60_satellite_render(sat, output.data(), ob, to);
                } else {
                    const uint32_t n = N60AdaptiveSRCPullInterleaved(src, output.data(), ob);
                    std::fill(output.begin() + n, output.end(), 0.0f);
                }
                for (uint32_t i = 0; i < ob; ++i) {
                    if (std::fabs(output[i]) > peak) {
                        peak = std::fabs(output[i]);
                        peakAt = to + i / out;
                    }
                }
            }
            ++j;
        }
    }
    n60_satellite_destroy(sat);
    N60AdaptiveSRCDestroy(src);
    if (peak <= 0.05) return -1;
    return (peakAt - static_cast<double>(impulseFrame) / in) * in;
}

// Sample k of n spreads the output phase and the impulse's position in its block over [0, 1) independently (the phase
// steps by 5/n, coprime with n), so the mean is the delay of a sample at a random instant.
double phaseOf(int k, int n) { return ((k * 5) % n + 0.5) / n; }
double positionOf(int k, int n) { return (k + 0.5) / n; }

// The rule the total applies (`SignalPathInputBuffering.make`): half the shorter of the capture period (the block) and
// the output period, in input frames.
double meanWait(double in, double out) { return std::min<double>(kBlock, kBlock * in / out) / 2.0; }

// G21: the clock core over sixteen phase and position samples.
void checkClock(double in, double out) {
    constexpr int kSamples = 16;
    double sum = 0;
    uint32_t target = 0;
    for (int k = 0; k < kSamples; ++k) {
        const double d = measure(in, out, true, phaseOf(k, kSamples), positionOf(k, kSamples), target);
        CHECK(d >= 0, "clock %.0f->%.0f sample %d: impulse not found", in, out, k);
        CHECK(d >= target - 2.0 && d <= target + kBlock + 2.0,
              "clock %.0f->%.0f sample %d: delay %.1f outside [target %u, target + block %u]", in, out, k, d, target,
              kBlock);
        sum += d;
    }
    const double meanError = (sum / kSamples - (target + meanWait(in, out))) / in;
    CHECK(std::fabs(meanError) <= 0.002, "clock %.0f->%.0f: mean delay is %.3f ms off target + shorter period / 2", in,
          out, meanError * 1e3);
    CHECK(target > kBlock, "clock %.0f->%.0f: target %u must exceed the capture block %u", in, out, target, kBlock);
}

// G21: the legacy adaptive SRC once settled, over four phase and position samples (each run is 400 s of audio).
void checkLegacy(double in, double out) {
    constexpr int kSamples = 4;
    double sum = 0;
    uint32_t target = 0;
    for (int k = 0; k < kSamples; ++k) {
        const double d = measure(in, out, false, phaseOf(k, kSamples), positionOf(k, kSamples), target);
        CHECK(d >= 0, "legacy %.0f->%.0f sample %d: impulse not found", in, out, k);
        sum += d;
    }
    const double meanError = (sum / kSamples - (target + meanWait(in, out))) / in;
    CHECK(std::fabs(meanError) <= 0.003,
          "legacy %.0f->%.0f: at %.0f s the mean delay is %.3f ms off target + shorter period / 2", in, out,
          kLegacyImpulseAt, meanError * 1e3);
}

// G22: the anchored satellite path's latency includes its lead (buffer plus safety offset) one for one.
void checkAnchorLead(double masterRate, double satRate, uint32_t satBuf) {
    auto latency = [&](uint32_t leadMasterFrames) {
        n60_satellite_config c{};
        c.structSize = sizeof c;
        c.channels = 1;
        c.masterRate = masterRate;
        c.satelliteRate = satRate;
        c.masterBufferFrames = 512;
        c.satelliteBufferFrames = satBuf;
        c.flags = N60_CLOCK_SATELLITE_ANCHORED;
        c.anchorLeadFrames = leadMasterFrames;
        c.anchorHistoryFrames = 1024;
        n60_satellite *s = n60_satellite_create(&c);
        const double frames = s ? n60_satellite_latency_frames(s) : -1.0;
        n60_satellite_destroy(s);
        return frames;
    };
    const uint32_t lead = static_cast<uint32_t>(std::ceil((satBuf / satRate + 0.0003) * masterRate));
    const double base = latency(0), withLead = latency(lead);
    CHECK(base >= 0 && withLead >= 0, "anchored %.0f->%.0f: create failed", masterRate, satRate);
    const double expected = lead * satRate / masterRate;  // satellite frames
    CHECK(std::fabs((withLead - base) - expected) <= 1.0,
          "anchored %.0f->%.0f buffer %u: the lead adds %.2f satellite frames, expected %.2f", masterRate, satRate,
          satBuf, withLead - base, expected);
    CHECK(withLead / satRate >= satBuf / satRate, "anchored %.0f->%.0f: latency %.4f s below the satellite buffer",
          masterRate, satRate, withLead / satRate);
}

// The pairs, split so ctest can run them as parallel entries (core/CMakeLists.txt). No argument runs every group;
// otherwise each argument pair names a group: `clock 0..2` (four clock pairs each), `legacy 0..2` (one legacy pair
// each), and `anchor`.
struct Pair {
    double in, out;
};
const Pair kClockPairs[12] = {{44100, 48000},  {48000, 44100},  {88200, 48000},  {96000, 48000},
                              {176400, 48000}, {192000, 48000}, {352800, 48000}, {384000, 48000},
                              {48000, 96000},  {384000, 44100}, {44100, 384000}, {48000, 192000}};
const Pair kLegacyPairs[3] = {{44100, 48000}, {384000, 48000}, {48000, 96000}};

void runClock(int group) {
    for (int i = group * 4; i < group * 4 + 4; ++i) checkClock(kClockPairs[i].in, kClockPairs[i].out);
}

void runAnchor() {
    for (double m : kRates)
        for (uint32_t buf : {128u, 480u, 2048u}) checkAnchorLead(m, m == 48000 ? 44100 : 48000, buf);
    checkAnchorLead(48000, 384000, 4096);
}

}  // namespace

int main(int argc, char **argv) {
    if (argc <= 1) {
        for (int g = 0; g < 3; ++g) runClock(g);
        for (const Pair &p : kLegacyPairs) checkLegacy(p.in, p.out);
        runAnchor();
    }
    for (int a = 1; a < argc; ++a) {
        const std::string name = argv[a];
        if (name == "anchor") {
            runAnchor();
            continue;
        }
        const int group = a + 1 < argc ? std::atoi(argv[a + 1]) : -1;
        ++a;
        if (name == "clock" && group >= 0 && group < 3) {
            runClock(group);
        } else if (name == "legacy" && group >= 0 && group < 3) {
            checkLegacy(kLegacyPairs[group].in, kLegacyPairs[group].out);
        } else {
            std::fprintf(stderr, "unknown group %s %d\n", name.c_str(), group);
            return 2;
        }
    }
    if (failures == 0) std::printf("lipsync input delay ok\n");
    return failures == 0 ? 0 : 1;
}
