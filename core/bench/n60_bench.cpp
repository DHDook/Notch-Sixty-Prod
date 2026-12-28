// E20 S1: render benchmark harness for libn60core (portable C++, no Apple framework; see docs/PERFORMANCE.md).
//
// Scenarios (docs/epics/E20.md design note 3):
//   R1 stereo, every stage on, plus 2 subs      R2 5.1 plus 2 subs, room FIR per lane
//   R3 7.1.4 plus 4 subs                        R4 262,144-tap FIR on 2 and 8 lanes (R4a, R4b); 32,768 taps (R4c, R4d, E9 S8)
//   R5 binaural, 16 sources, 8,192 taps         R6 wide PEQ at the 512-slot cap (E6 G30)
//   R8 MIMO treatment stage, 8 sources, armed (E20 S8)   R11 five-band multiband with lookahead (E33 S5b)
//   R13 R2 plus denoiser, multiband, de-ess, image, crossfeed, crosstalk; R13s the same with them shed (E23 S7a)
//   R17 the E35 crosstalk canceller alone on two lanes at the design length (40 ms of taps: 2,048 at 48 kHz, 16,384 at
//       384 kHz), also at a 16-frame "tiny" block, where one callback in sixteen completes a 256-frame partition (E35 G7)
//   R18 surround from two speakers (E35 G6): the 7.1 capture-side virtual-speaker render (n60/xtc_surround.h, 20 ms early
//       responses and an 80 ms late tail) followed by the R17 canceller, both on one thread as on the driver path; also tiny,
//       and above 192 kHz a 32-frame "small" block, the smallest buffer the product renders it at there (E35 G19)
//   R19 the E14 UPMIX stage (correlation-mask upmix with the multichannel pass-through) on the 7.1.4 layout, front pair fed;
//       the STFT frame runs in the callback that completes each hop, so p99.9 and max read the worst callback (E14 G5);
//       also tiny (reported, not judged; E14 G7) and "reset": a ref-size block that starts with n60_graph_invalidate_history,
//       so the stage clears its engine history and delay rings in that callback (about 0.75 MB at 384 kHz), judged like ref (E14 G11)
//   R21 the R1 chain on stereo plus one sub with the E38 S9 linear-phase BASS_MGMT trailer at the longest the product
//       builds: L = 250 ms (the Music-only budget) less the 256-frame FIR partition, 2L + 1 taps per FIR (E38 G25); budget
//       as R1 (budgets.json: mean 25%, p99.9 50%)
//   R22 two stereo two-way routed speakers, phase compensated (E38 S10 part 2, G53): four way lanes, each with a DRIVER_FIR
//       of the longest C the product builds (L = 250 ms less the partition, 2L + 1 taps, the long scheme); budget as R1
//   R14 / R15 / R16 rebuild in progress on the R1 / R2 chain / R4b long FIR: blocks timed only while a publish warms and fades (E23 S6)
//   R24 block FxLMS (worker side adaptive ANC): two cores, 512 taps, 128-tap secondary path, fed frames / decimation factor
//       decimated samples per block (E20 S11)
//   R25 / R25b the compressor in upward mode with mix 50% and an RMS detector on 2 / 8 lanes (E38 S33, G134); budget as R1
//   R7 ANC lane feed maths, offline (built only with -DN60_BENCH_ANC; compute only, nothing reaches a device)
// at the eight standard rates and two block sizes: "ref" is 2.67 ms (128 frames at 48 kHz, 1,024 at 384 kHz) and
// "stress" a quarter of that. Load = render time / buffer period on one core. Each cell reports the best
// (lowest) of the repetitions for both the mean load and the p99.9 block load (a hosted runner's neighbour load only adds
// time to single repetitions; a real regression slows all of them), plus the worst block seen (max). Cells with a budget
// run up to 9 repetitions and stop at the first under budget, and cells still over after the sweep get up to 3 later passes (--retry-passes, G33); others run --runs (default 5).
// Any cell over a budget or over 1.5x its baseline after the sweep gets those later passes too (E1 nightly health).
//
// Output is flat JSON ("R1/48000/ref/mean": 0.0123). --baseline compares every */mean key with a stored file:
// fail above 1.5x, warn above 1.2x. --budgets checks the "ref" rows (and the "tiny" rows of R17, and of R18 up to 192 kHz, and R19's "reset" row) against budgets.json (E20 Q1); budget breaches
// are warnings until --enforce-budgets (turned on by E20 S10). --profile-only skips the load numbers (the hooks distort
// them) and reports only the profile rows. With a build that defines N60_GRAPH_PROFILE for
// libn60core (see n60/profile.h), --profile also reports per-stage-kind ns per lane-sample ("R1/48000/prof/17").
//
// Realtime: this is a test tool; it allocates freely outside the timed region and never inside process().
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <condition_variable>
#include <map>
#include <mutex>
#include <atomic>
#include <thread>
#include <sstream>
#include <string>
#include <vector>

#include "n60/fxlms.h"
#include "graph_debug.hpp"  // E23 S5e: how long the control state goes on settling while idle
#include "n60/graph.h"
#include "n60/mimo.h"
#include "n60/profile.h"
#include "n60/xtc_surround.h"

#ifdef N60_BENCH_ANC
#include "n60/anc_lane_feed.h"
#endif

// -DN60_BENCH_PROFILE links the per-stage hooks of a libn60core built with -DN60_GRAPH_PROFILE; without it the
// harness runs against product objects and --profile is a no-op.
#ifdef N60_BENCH_PROFILE
static void profReset() { n60_profile_reset(); }
static uint32_t profRead(n60_profile_entry *e, uint32_t n) { return n60_profile_read(e, n); }
#else
static void profReset() {}
static uint32_t profRead(n60_profile_entry *, uint32_t) { return 0; }
#endif

namespace {

constexpr double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
constexpr uint32_t kMaxLanes = 64;  // N60_GRAPH_MAX_CHANNELS (R23c runs 64 lanes at 48 kHz)

uint64_t mix(uint64_t x) {
    x += 0x9E3779B97F4A7C15ull;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ull;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBull;
    return x ^ (x >> 31);
}
float noise(uint64_t pos, uint64_t seed) {
    return static_cast<float>(static_cast<int64_t>(mix(pos * 64 + seed * 0x1000193ull)) >> 40) / 8388608.0f * 0.25f;
}
std::vector<float> decaying(uint32_t taps, uint64_t seed, float scale) {
    std::vector<float> h(taps);
    for (uint32_t n = 0; n < taps; ++n) h[n] = noise(n, seed) * scale * static_cast<float>(std::exp(-6.0 * n / taps));
    return h;
}

// Block lengths: ref is 128 frames scaled by the rate's octave above 48 kHz, stress is a quarter of it.
uint32_t refFrames(double rate) {
    uint32_t f = 128;
    for (double r = 88000; r <= rate; r *= 2) f *= 2;
    return f;
}

// ---- Scenario graph description ---------------------------------------------------------------------------------

struct Built {
    std::deque<std::vector<float>> store;
    std::vector<n60_stage_desc> stages;
    n60_layout_graph *layoutGraph = nullptr;
    n60_graph_desc desc{};
    uint32_t lanes = 0;
    bool ok = true;
    std::string why;
    ~Built() { n60_layout_graph_free(layoutGraph); }

    const float *keep(std::vector<float> v) {
        store.push_back(std::move(v));
        return store.back().data();
    }
    void add(uint32_t kind, uint32_t id, std::vector<float> p, uint64_t mask = 0, uint32_t laneA = N60_LANE_ALL, uint32_t laneB = 0,
             uint32_t flags = 0) {
        n60_stage_desc s;
        std::memset(&s, 0, sizeof s);
        s.structSize = sizeof s;
        s.flags = flags;
        s.kind = kind;
        s.stageId = id;
        s.laneA = mask != 0 ? 0 : laneA;
        s.laneB = laneB;
        s.laneMask = mask;
        s.paramCount = static_cast<uint32_t>(p.size());
        s.params = p.empty() ? nullptr : keep(std::move(p));
        stages.push_back(s);
    }
    void begin(double rate, uint32_t block, uint32_t laneCount) {
        lanes = laneCount;
        std::memset(&desc, 0, sizeof desc);
        desc.structSize = sizeof desc;
        desc.abiVersion = N60_GRAPH_ABI_VERSION;
        desc.sampleRate = rate;
        desc.maxBlockFrames = block;
        desc.inputChannels = desc.outputChannels = laneCount;
        desc.firScheme = N60_FIR_SCHEME_NONUNIFORM;
    }
    const n60_graph_desc *finish() {
        desc.stages = stages.data();
        desc.stageCount = static_cast<uint32_t>(stages.size());
        return &desc;
    }
};

uint64_t maskOf(uint32_t first, uint32_t count) {
    uint64_t m = 0;
    for (uint32_t i = 0; i < count; ++i) m |= 1ull << (first + i);
    return m;
}

// E23 S7a: the enhancement stages R13 adds to the R2 chain. extras 1: denoiser on the mains, multiband (10 ms look-ahead),
// de-esser, image, crossfeed and crosstalk on the front pair, all running. extras 2: the same with steps 2 and 3 of the overload
// step-down built shed (N60_STAGE_FLAG_SHED), so they cost only their delay rings.
enum Extras { kExtrasNone = 0, kExtrasOn = 1, kExtrasShed = 2 };

// Every stage of the production chain on `mains` main lanes (0..mains-1) and `subs` sub lanes after them.
// `bassPhase`: an optional BASS_MGMT phase trailer (E38 S9, R21); it adds the extension word and the LR4 filter spec it needs.
void fullChain(Built &b, double rate, uint32_t mains, uint32_t subs, uint32_t roomTaps, int extras = kExtrasNone,
               const std::vector<float> *bassPhase = nullptr) {
    const uint32_t shed = extras == kExtrasShed ? N60_STAGE_FLAG_SHED : 0u;
    const uint32_t lanes = mains + subs;
    const uint64_t mainMask = maskOf(0, mains);
    std::vector<float> cleanup(26, 0.0f);
    cleanup[0] = 1; cleanup[1] = 1; cleanup[2] = 20; cleanup[3] = 1; cleanup[5] = 50; cleanup[6] = 3; cleanup[7] = 20; cleanup[9] = 50;
    for (int i = 10; i < 26; ++i) cleanup[i] = -30;
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_METER_IN, 2, {});
    b.add(N60_STAGE_GAIN, 3, {0.8f});
    b.add(N60_STAGE_CLEANUP, 4, cleanup, 0, 0, 1);
    if (extras != kExtrasNone) b.add(N60_STAGE_DENOISER, 20, {1, 1, 0, -60, 0, 0, 0, 0, 0}, mainMask, 0, 0, shed);
    b.add(N60_STAGE_PEQ, 5, {0, 60, 9, 2, 2, 6000, -6, 0.7f, 0, 250, -3, 1.2f, 0, 1500, 2, 1.5f});
    b.add(N60_STAGE_DYN_EQ, 6, {1, 0, 1000, 1, 0, -40, 3, -12, 10, 100, 0, -40, 3, 6, 0, 20});
    b.add(N60_STAGE_FIR, 7, decaying(2048, 5, 0.02f), mainMask);
    if (extras != kExtrasNone) {
        b.add(N60_STAGE_IMAGE, 23, {0, 1, 1, 80, 3000, 0.5f, 1.5f, 1.5f}, 0, 0, 1, shed);
        b.add(N60_STAGE_DEESS, 22, {1, 1500, -3, 1, 2000, -40, 4, -12, 0.5f, 1, 1000, 0}, 0, 0, 1, shed);
        std::vector<float> mb = {1, 120, 3000, 0, 0, -40, -40, -40, 4, 4, 4, 5, 5, 5, 300, 300, 300, 6, 6, 6, 80, 0, 0, 1.5f, 0, -1.5f, 0, 0, 0,
                                 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 100, static_cast<float>(static_cast<uint32_t>(rate * 0.010)), 1};
        b.add(N60_STAGE_MULTIBAND, 21, mb, 0, 0, 1, shed);
    }
    b.add(N60_STAGE_COMPRESSOR, 8, {-30, 4, 6, 5, 80, 2, 0, 1, 100, 1});
    b.add(N60_STAGE_EXPANDER, 9, {-50, 2, -20, 5, 80, 1});
    b.add(N60_STAGE_METER_OUT, 10, {});
    std::vector<float> bm = {80, 0, static_cast<float>(mains), -1, 120, 0, 0, 0, 0};
    if (subs > 1) {
        bm.push_back(static_cast<float>(subs - 1));  // extension word: extra subs
        for (uint32_t s = 1; s < subs; ++s) { bm.push_back(static_cast<float>(mains + s)); bm.push_back(0); bm.push_back(0); bm.push_back(0); }
    } else if (bassPhase != nullptr) {
        bm.push_back(0);  // extension word: no extra subs (the filter spec and phase trailers need it)
    }
    if (bassPhase != nullptr) {
        bm.insert(bm.end(), {static_cast<float>(N60_GRAPH_FILTER_LINKWITZ_RILEY), 4, static_cast<float>(N60_GRAPH_FILTER_LINKWITZ_RILEY), 4});
        bm.insert(bm.end(), bassPhase->begin(), bassPhase->end());
    }
    b.add(N60_STAGE_BASS_MGMT, 11, bm, mainMask);
    b.add(N60_STAGE_ROOM_FIR, 12, decaying(roomTaps, 6, 0.02f), mainMask);
    b.add(N60_STAGE_AMBIENT, 13, {3, 100, 0, 1, 1000, 1, 1, 8000, 0, 1});
    b.add(N60_STAGE_CORE_DYNAMICS, 14, {-30, 4, 6, 5, 80, 2, 0, 1, 100, 1});
    if (extras != kExtrasNone) {
        b.add(N60_STAGE_CROSSFEED, 24, {0.3f}, 0, 0, 1, shed);
        b.add(N60_STAGE_CROSSTALK, 25, {8, 2, 0.7f, 6, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0}, 0, 0, 1, shed);
    }
    b.add(N60_STAGE_OUTPUT_GAIN, 15, {0.9f});
    b.add(N60_STAGE_PROTECTION, 16, {1, -1, 1, 50, 5, 1, 2});
    b.add(N60_STAGE_FINAL_SANITISE, 17, {});
    b.add(N60_STAGE_FINAL_METER, 18, {});
    (void)rate;
    (void)lanes;
}

void longFir(Built &b, uint32_t lanes, uint32_t taps = 262144) {
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_FIR, 2, decaying(taps, 7, 0.01f));
    b.add(N60_STAGE_FINAL_METER, 3, {});
    (void)lanes;
}

void widePeq(Built &b, double rate) {
    b.add(N60_STAGE_SANITISE, 1, {});
    const double top = std::min(18000.0, 0.45 * rate);
    for (uint32_t st = 0; st < 32; ++st) {  // 32 stages x 16 sections = the 512-slot cap
        std::vector<float> p;
        for (uint32_t s = 0; s < 16; ++s) {
            const double u = (st * 16.0 + s) / 511.0;
            p.push_back(0);
            p.push_back(static_cast<float>(30.0 * std::pow(top / 30.0, u)));
            p.push_back((s & 1u) ? 1.0f : -1.0f);
            p.push_back(1.4f);
        }
        b.add(N60_STAGE_PEQ, 10 + st, p);
    }
    b.add(N60_STAGE_FINAL_METER, 3, {});
}

// R8 (E20 S8, G30): the E19 MIMO treatment stage armed on 8 source lanes with 4,096 low-rate taps per filter, the
// largest the stage accepts. It already runs its filters at fs/D (graph.h "MIMO treatment"), so this is the cost of the
// treatment injection filters as shipped.
void mimoTreatment(Built &b, double rate, uint32_t S = 8) {
    uint32_t D = 0;
    double lr = 0;
    n60_mimo_low_rate(rate, &D, &lr);
    const uint32_t T = 4096;
    std::vector<float> p = {static_cast<float>(D), static_cast<float>(T), static_cast<float>(S), 0.0f, 1.0f, 0.0f, 0.0f, 0.0f};
    for (uint32_t s = 0; s < S; ++s) p.push_back(10.0f);
    const std::vector<float> taps = decaying(S * S * T, 11, 0.001f);
    p.insert(p.end(), taps.begin(), taps.end());
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_MIMO, 2, p, maskOf(0, S));
    b.add(N60_STAGE_FINAL_METER, 3, {});
}

// R11 (E33 S5b): the multiband compressor stage on its own at its maximum: five bands, LR8 corners, RMS detectors, auto release
// and a 10 ms lookahead, enabled. Pair stage on lanes 0 and 1.
void multiband5(Built &b, double rate) {
    std::vector<float> p(73, 0.0f);
    p[0] = 1; p[44] = 5; p[1] = 80; p[2] = 400; p[45] = 2000; p[46] = 8000;
    p[3] = p[4] = p[47] = p[48] = 1;  // LR8
    for (uint32_t k = 0; k < 12; ++k) {
        for (uint32_t band = 0; band < 5; ++band) {
            const uint32_t idx = band < 3 ? 5 + 3 * k + band : 49 + 2 * k + (band - 3);
            const float v[12] = {-24.0f, 3.0f, 10.0f, 150.0f, 6.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 1.0f};
            p[idx] = v[k];
        }
    }
    p[41] = 50;
    p[42] = static_cast<float>(static_cast<uint32_t>(rate * 0.010));
    p[43] = 1;
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_MULTIBAND, 2, p, 0, 0, 1);
    b.add(N60_STAGE_FINAL_METER, 3, {});
}

// R25 / R25b (E38 S33, G134): the compressor stage alone in upward mode with parallel mix: RMS detector (20 ms), 1 ms attack,
// 200 ms release, T -30 dBFS, 2:1, 6 dB knee, max boost 10 dB, floor -60 dBFS, mix 50%, all lanes linked, 20-value block.
// R25 on 2 lanes, R25b on 8.
void upwardCompressor(Built &b) {
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_COMPRESSOR, 2, {-30, 2, 6, 1, 200, 0, 0, 0, 0, 1, 50, 100, 1, 20, 0, 0, 0, 1, 10, -60});
    b.add(N60_STAGE_FINAL_METER, 3, {});
}

// E38 S18: the HPR dynamics restore (two-stage separator cascade, loudness, Contrast, ceiling) at Attacks 1 and Contrast 1 on
// every lane, linked: R23 on 2 lanes, R23b on 8 (the Q32 lane cap at 384 kHz), R23c on 64 (the cap at 48 kHz).
// The stage refuses more than N60_RESTORE_HPR_MAX_LANE_RATE / rate lanes, so a row asks for min(requested, cap) lanes.
uint32_t hprLanes(double rate, uint32_t requested) {
    return std::min(requested, static_cast<uint32_t>(N60_RESTORE_HPR_MAX_LANE_RATE / rate + 1e-9));
}
void dynRestoreHpr(Built &b, double rate, uint32_t lanes) {
    n60_restore_hpr_settings s{};
    s.structSize = sizeof s;
    n60_restore_hpr_default_settings(&s);
    s.attacks = 1.0f;
    s.contrast = 1.0f;
    std::vector<float> p(N60_RESTORE_HPR_PARAM_COUNT);
    n60_restore_hpr_build_params(&s, rate, p.data(), N60_RESTORE_HPR_PARAM_COUNT, nullptr);
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_DYN_RESTORE_HPR, 2, p, maskOf(0, lanes));
    b.add(N60_STAGE_FINAL_METER, 3, {});
}

// Scenario ids. R4 splits into 2 and 8 lanes.
const char *const kScenarioIds[] = {"R1", "R2", "R3", "R4a", "R4b", "R4c", "R4d", "R5", "R6", "R7", "R8", "R9", "R10", "R11", "R12", "R12w", "R13", "R13s", "R14", "R15", "R16", "R17", "R18", "R19", "R21", "R22", "R23", "R23b", "R23c", "R24", "R25", "R25b"};

bool buildScenario(const std::string &id, double rate, uint32_t block, Built &b) {
    if (id == "R1") { b.begin(rate, block, 4); fullChain(b, rate, 2, 2, 8192); return true; }
    // R21 (E38 S9, G25): the R1 chain on stereo plus one sub with the longest linear-phase bass trailer the product builds
    // (the Music-only 250 ms budget less the FIR partition; the render cost depends only on the tap counts).
    if (id == "R21") {
        const uint32_t L = std::min(static_cast<uint32_t>(rate * 0.25) - N60_FIR_PARTITION_FRAMES, N60_BASS_PHASE_MAX_LATENCY_FRAMES);
        const uint32_t taps = std::min(2 * L + 1, N60_FIR_MAX_TAPS_LONG);
        std::vector<float> phase = {static_cast<float>(N60_BASS_PHASE_LINEAR), static_cast<float>(L), static_cast<float>(taps),
                                    static_cast<float>(taps)};
        const std::vector<float> high = decaying(taps, 21, 0.01f), low = decaying(taps, 22, 0.01f);
        phase.insert(phase.end(), high.begin(), high.end());
        phase.insert(phase.end(), low.begin(), low.end());
        b.begin(rate, block, 3);
        fullChain(b, rate, 2, 1, 8192, kExtrasNone, &phase);
        return true;
    }
    // R22 (E38 S10 part 2, G53): the routed C. Four way lanes (two stereo two-way speakers), each with its DRIVER_FIR at the
    // longest the product builds (the Music-only budget's L; a C merged with a linearisation is capped by the FIR scheme).
    // The scenario declares no group delay (render cost is the same); the product declares C's latency in the graph spec.
    if (id == "R22") {
        const uint32_t L = std::min(static_cast<uint32_t>(rate * 0.25) - N60_FIR_PARTITION_FRAMES, N60_BASS_PHASE_MAX_LATENCY_FRAMES);
        const uint32_t taps = std::min(2 * L + 1, N60_FIR_MAX_TAPS_LONG);
        b.begin(rate, block, 4);
        b.add(N60_STAGE_SANITISE, 1, {});
        for (uint32_t l = 0; l < 4; ++l) b.add(N60_STAGE_DRIVER_FIR, 10 + l, decaying(taps, 60 + l, 0.01f), 1ull << l);
        b.add(N60_STAGE_FINAL_METER, 3, {});
        return true;
    }
    if (id == "R2") { b.begin(rate, block, 8); fullChain(b, rate, 6, 2, 4096); return true; }
    if (id == "R3") { b.begin(rate, block, 16); fullChain(b, rate, 12, 4, 4096); return true; }
    if (id == "R4a") { b.begin(rate, block, 2); longFir(b, 2); return true; }
    if (id == "R4b") { b.begin(rate, block, 8); longFir(b, 8); return true; }
    // E9 S1 benchmark rows: the 32,768-tap FIR (the uniform scheme's ceiling) on 2 and 8 lanes, the comparison for R4a and R4b.
    if (id == "R4c") { b.begin(rate, block, 2); longFir(b, 2, 32768); return true; }
    if (id == "R4d") { b.begin(rate, block, 8); longFir(b, 8, 32768); return true; }
    if (id == "R8") { b.begin(rate, block, 8); mimoTreatment(b, rate); return true; }
    // E1 S11 (G6): R9 is the same stage at the approved maximum of 32 sources (R8 uses 8).
    if (id == "R9") { b.begin(rate, block, N60_MIMO_MAX_SOURCES); mimoTreatment(b, rate, N60_MIMO_MAX_SOURCES); return true; }
    // R10 is the R1 full chain; runCell adds the ANC lane feed to every block (the combined cost; R7 is the feed alone).
    if (id == "R10") { b.begin(rate, block, 4); fullChain(b, rate, 2, 2, 8192); return true; }
    if (id == "R11") { b.begin(rate, block, 2); multiband5(b, rate); return true; }
    if (id == "R25") { b.begin(rate, block, 2); upwardCompressor(b); return true; }
    if (id == "R25b") { b.begin(rate, block, 8); upwardCompressor(b); return true; }
    if (id == "R23") { { const uint32_t n = hprLanes(rate, 2); b.begin(rate, block, n); dynRestoreHpr(b, rate, n); } return true; }
    if (id == "R23b") { { const uint32_t n = hprLanes(rate, 8); b.begin(rate, block, n); dynRestoreHpr(b, rate, n); } return true; }
    if (id == "R23c") { { const uint32_t n = hprLanes(rate, 64); b.begin(rate, block, n); dynRestoreHpr(b, rate, n); } return true; }
    // R12 and R12w (E23 S5a): the R1 chain with the idle policy on and exact-zero input. R12 times blocks while idle; R12w
    // times the first non-zero block after idle (the wake block). runCell drives them.
    if (id == "R12" || id == "R12w") { b.begin(rate, block, 4); fullChain(b, rate, 2, 2, 8192); return true; }
    // R13 and R13s (E23 S7a): the R2 chain with the enhancement stages on; R13s has steps 2 and 3 of the overload step-down shed.
    if (id == "R13") { b.begin(rate, block, 8); fullChain(b, rate, 6, 2, 4096, kExtrasOn); return true; }
    if (id == "R13s") { b.begin(rate, block, 8); fullChain(b, rate, 6, 2, 4096, kExtrasShed); return true; }
    // R14 and R15 (E23 S6, G10): the R1 and R2 chains while a rebuild is in progress. runCell publishes the same description
    // again and times only the blocks from adoption to the end of the fade, when both graphs render.
    if (id == "R14") { b.begin(rate, block, 4); fullChain(b, rate, 2, 2, 8192); return true; }
    if (id == "R15") { b.begin(rate, block, 8); fullChain(b, rate, 6, 2, 4096); return true; }
    // R16: 8 lanes, each with its own 262,144-tap FIR (no shared spectra), while it rebuilds: the lazy carry of the long
    // histories dominates the render, and the publish partitions eight distinct filters.
    if (id == "R16") {
        b.begin(rate, block, 8);
        b.add(N60_STAGE_SANITISE, 1, {});
        for (uint32_t l = 0; l < 8; ++l) b.add(N60_STAGE_FIR, 10 + l, decaying(262144, 30 + l, 0.01f), 1ull << l);
        b.add(N60_STAGE_FINAL_METER, 3, {});
        return true;
    }
    // R17 (E35 S3, G7): the CROSSTALK stage as production builds it, [T, m, strength, headroom dB, 4 T taps], with the design's
    // tap count (the power of two at or above 40 ms) and modelling delay T / 2.
    if (id == "R17" || id == "R18") {
        uint32_t taps = 256;
        while (taps < 0.04 * rate) taps *= 2;
        std::vector<float> p{float(taps), float(taps / 2), 1.0f, 10.0f};
        for (uint32_t f = 0; f < 4; ++f) {
            const std::vector<float> h = decaying(taps, 40 + f, f == 0 || f == 3 ? 0.5f : 0.2f);
            p.insert(p.end(), h.begin(), h.end());
        }
        b.begin(rate, block, 2);
        b.add(N60_STAGE_CROSSTALK, 1, std::move(p), 0, 0, 1);
        return true;
    }
    // R19 (E14 S2, G5): SANITISE, UPMIX at strength 1 on every lane of the 7.1.4 layout (roles as n60_layout_standard),
    // FINAL_METER. The harness feeds noise on every lane, which holds the stage in pass-through; R19 feeds the front pair
    // only (gFedLanes = 2, set around the timing in runCellPublish), so the engine output is what is timed.
    if (id == "R19") {
        n60_layout lay;
        n60_layout_standard(N60_LAYOUT_7_1_4, &lay);
        std::vector<float> p{1.0f, 1.0f};
        for (uint32_t c = 0; c < lay.channelCount; ++c) p.push_back(float(lay.roles[c]));
        b.begin(rate, block, lay.channelCount);
        b.add(N60_STAGE_SANITISE, 1, {});
        b.add(N60_STAGE_UPMIX, 2, std::move(p), maskOf(0, lay.channelCount));
        b.add(N60_STAGE_FINAL_METER, 3, {});
        return true;
    }
    if (id == "R6") { b.begin(rate, block, 2); widePeq(b, rate); return true; }
    if (id == "R5") {
        n60_layout lay;
        n60_layout_standard(N60_LAYOUT_9_1_6, &lay);
        const uint32_t taps = 8192;
        std::vector<float> ir(static_cast<size_t>(lay.channelCount) * 2 * taps);
        for (size_t i = 0; i < ir.size(); ++i) ir[i] = noise(i, 9) * 0.5f * static_cast<float>(std::exp(-6.0 * double(i % taps) / taps));
        n60_binaural_profile p;
        std::memset(&p, 0, sizeof p);
        p.structSize = sizeof p;
        p.taps = taps;
        p.orientations = 1;
        p.equalEarChannel = -1;
        p.responses = ir.data();
        n60_layout_options o;
        std::memset(&o, 0, sizeof o);
        o.structSize = sizeof o;
        o.sampleRate = rate;
        o.maxBlockFrames = block;
        o.layout = &lay;
        o.graphChannels = lay.channelCount;
        o.mode = N60_MODE_BINAURAL;
        o.binaural = &p;
        o.protection = 1;
        if (n60_layout_graph_build(&o, &b.layoutGraph) != N60_STATUS_OK) { b.why = "layout build failed"; return false; }
        b.lanes = lay.channelCount;
        b.desc = *n60_layout_graph_desc(b.layoutGraph);
        return true;
    }
    return false;
}

// ---- Timing -----------------------------------------------------------------------------------------------------

struct Cell {
    double mean = 0, p999 = 0, max = 0;
};

using Clock = std::chrono::steady_clock;

struct Signal {
    std::vector<float> data;
    Signal() : data((1u << 16) + 4096) { for (size_t i = 0; i < data.size(); ++i) data[i] = noise(i, 3); }
    const float *at(uint64_t blk, uint32_t lane, uint32_t frames) const {
        return data.data() + ((blk * 509u + lane * 7919u) % (1u << 16)) + 0 * frames;
    }
};

struct Config {
    std::vector<double> rates{std::begin(kRates), std::end(kRates)};
    std::vector<std::string> scenarios{std::begin(kScenarioIds), std::end(kScenarioIds)};
    double seconds = 0.2;
    int runs = 5;
    int retryPasses = 3;    // G33: later passes over the cells still over budget, each keeping its best
    int gateRuns = 9;       // G33: most repetitions of a budget-gated cell; it stops early once one is under its budgets
    double limMean = 0, limP999 = 0;  // budget of the cell being timed (0 = none); set per cell by the caller
    bool profile = false, profileOnly = false, enforceBudgets = false, selfTest = false;
    uint32_t workers = 0;  // E20 S10: R2 and R3 also run on this many worker threads (label "refw"), the budget rows
    std::string out, baseline, budgets;
};

struct Rep { double mean, p999, max; };

// G33: a cell is the best (minimum) mean and p99.9 over its repetitions: a shared runner's neighbour load only ever adds
// time, so one quiet repetition shows what the code can do, while a real regression slows every repetition and still
// fails. `one` times one repetition. A cell with a budget (lim* > 0) gets up to gateRuns repetitions and stops as soon as
// the best so far is under both budgets (at least one repetition always runs); other cells run `runs` repetitions.
template <class F>
bool bestOfRuns(const Config &cfg, F one, Cell &cell) {
    const bool gated = cfg.limMean > 0 || cfg.limP999 > 0;
    const int most = gated ? std::max(cfg.gateRuns, cfg.runs) : cfg.runs;
    std::vector<double> means;
    double bestP = 1e300, worst = 0;
    for (int run = 0; run < most; ++run) {
        Rep r;
        if (!one(r)) return false;
        means.push_back(r.mean);
        bestP = std::min(bestP, r.p999);
        worst = std::max(worst, r.max);
        const double bestM = *std::min_element(means.begin(), means.end());
        if (gated && (cfg.limMean <= 0 || bestM <= cfg.limMean) && (cfg.limP999 <= 0 || bestP <= cfg.limP999)) break;
    }
    cell.mean = *std::min_element(means.begin(), means.end());
    cell.p999 = bestP;
    cell.max = worst;
    return true;
}

// Lanes at or above this index are fed exact zeros (R19 feeds the front pair only; every other scenario feeds all lanes).
uint32_t gFedLanes = 64;

bool graphRun(n60_graph *g, uint32_t lanes, uint32_t frames, uint64_t blk, const Signal &sig, std::vector<float> &outBuf) {
    static const std::vector<float> zeros(4096, 0.0f);
    const float *ip[kMaxLanes];
    float *op[kMaxLanes];
    for (uint32_t l = 0; l < lanes; ++l) { ip[l] = l < gFedLanes ? sig.at(blk, l, frames) : zeros.data(); op[l] = outBuf.data() + size_t(l) * 4096; }
    const bool ok = n60_graph_process(g, ip, op, frames) == N60_STATUS_OK;
    n60_graph_collect(g);
    return ok;
}

// E14 S4 (G11): when non-zero, R19 times only blocks that start with a history reset, one in every gResetEvery blocks (the
// blocks between run untimed so the STFT frames that follow a reset are part of the steady state, not the timed set).
uint32_t gResetEvery = 0;

// Times `cfg.seconds` worth of reset blocks (at least 32): n60_graph_invalidate_history then one block, inside the timing, as a
// bridge does in the callback that resumes after a discontinuity.
bool timeReset(n60_graph *g, uint32_t lanes, double rate, uint32_t frames, const Config &cfg, Cell &cell, bool &finite) {
    static const Signal sig;
    std::vector<float> outBuf(size_t(lanes) * 4096, 0.0f);
    const double period = frames / rate;
    const uint64_t blocks = std::max<uint64_t>(32, static_cast<uint64_t>(cfg.seconds * rate / frames));
    uint64_t blk = 0;
    for (int i = 0; i < 64; ++i) if (!graphRun(g, lanes, frames, blk++, sig, outBuf)) return false;  // warm-up
    std::vector<double> times(blocks);
    finite = true;
    return bestOfRuns(cfg, [&](Rep &r) {
        double sum = 0;
        for (uint64_t i = 0; i < blocks; ++i) {
            for (uint32_t k = 1; k < gResetEvery; ++k) if (!graphRun(g, lanes, frames, blk++, sig, outBuf)) return false;
            const auto t0 = Clock::now();
            n60_graph_invalidate_history(g);
            const bool ok = graphRun(g, lanes, frames, blk++, sig, outBuf);
            const auto t1 = Clock::now();
            if (!ok) return false;
            times[i] = std::chrono::duration<double>(t1 - t0).count() / period;
            sum += times[i];
        }
        for (uint32_t l = 0; l < lanes; ++l) for (uint32_t i = 0; i < frames; ++i) if (!std::isfinite(outBuf[size_t(l) * 4096 + i])) finite = false;
        std::vector<double> sorted(times);
        std::sort(sorted.begin(), sorted.end());
        r = {sum / blocks, sorted[std::min<size_t>(sorted.size() - 1, static_cast<size_t>(0.999 * sorted.size()))], sorted.back()};
        return true;
    }, cell);
}

// Runs `runs` passes of `blocks` blocks; fills the cell and (optionally) the per-kind profile. Returns false on error.
bool timeGraph(n60_graph *g, uint32_t lanes, double rate, uint32_t frames, const Config &cfg, Cell &cell, bool &finite) {
    static const Signal sig;
    std::vector<float> outBuf(size_t(lanes) * 4096, 0.0f);
    const double period = frames / rate;
    const uint64_t blocks = std::max<uint64_t>(32, static_cast<uint64_t>(cfg.seconds * rate / frames));
    uint64_t blk = 0;
    for (int i = 0; i < 64; ++i) if (!graphRun(g, lanes, frames, blk++, sig, outBuf)) return false;  // warm-up
    std::vector<double> times(blocks);
    finite = true;
    return bestOfRuns(cfg, [&](Rep &r) {
        double sum = 0;
        for (uint64_t i = 0; i < blocks; ++i) {
            const auto t0 = Clock::now();
            const bool ok = graphRun(g, lanes, frames, blk++, sig, outBuf);
            const auto t1 = Clock::now();
            if (!ok) return false;
            times[i] = std::chrono::duration<double>(t1 - t0).count() / period;
            sum += times[i];
        }
        for (uint32_t l = 0; l < lanes; ++l) for (uint32_t i = 0; i < frames; ++i) if (!std::isfinite(outBuf[size_t(l) * 4096 + i])) finite = false;
        std::vector<double> sorted(times);
        std::sort(sorted.begin(), sorted.end());
        r = {sum / blocks, sorted[std::min<size_t>(sorted.size() - 1, static_cast<size_t>(0.999 * sorted.size()))], sorted.back()};
        return true;
    }, cell);
}

#ifdef N60_BENCH_ANC
bool timeAnc(double rate, uint32_t frames, const Config &cfg, Cell &cell, n60_graph *chain = nullptr, uint32_t chainLanes = 0) {
    constexpr uint32_t kCh = 6;
    N60AncLaneFeedConfig c = {};
    N60SpeakerBusSplitterSnapshot splitter;
    if (!N60SpeakerBusSplitterSnapshotMake(rate, N60SpeakerCrossoverModeMainsSub, 80.0, N60CrossoverTopologyLinkwitzRiley24, 2000.0,
                                           N60CrossoverTopologyLinkwitzRiley24, 1.0f, false, false, 80.0, 0.707, &splitter)) return false;
    N60ActiveQuietZoneSnapshot tonal = N60ActiveQuietZoneSnapshotMakeBypassed();
    N60ActiveQuietZoneToneSnapshot t[1] = {};
    t[0].frequencyHz = 60.0; t[0].leftReal = 0.05f; t[0].rightReal = 0.05f;
    if (!N60ActiveQuietZoneSnapshotSet(&tonal, t, 1u, 64u, rate, true)) return false;
    tonal.armGeneration = 1;
    c.sampleRate = rate; c.maxBlockFrames = 4096; c.channels = kCh;
    c.programmeLeft = 0; c.programmeRight = 1; c.sourceLeft = 2; c.sourceRight = 3; c.sourceSub = 4;
    c.splitter = splitter; c.peakLimit = 1.0f; c.fadeInSeconds = 0.0;
    N60AncLaneFeed *feed = N60AncLaneFeedCreate(&c);
    if (feed == nullptr) return false;
    N60AncLaneFeedSetTonalSnapshot(feed, &tonal);
    N60AncLaneFeedArm(feed);  // offline compute only: nothing here reaches a device
    N60AncLaneFeedRenewLease(feed, static_cast<uint64_t>(rate * 3600.0));
    static const Signal sig;
    std::vector<float> outBuf(size_t(kCh) * 4096);
    std::vector<float> chainOut(size_t(chainLanes) * 4096);
    const float *ip[kCh];
    float *op[kCh];
    const double period = frames / rate;
    const uint64_t blocks = std::max<uint64_t>(32, static_cast<uint64_t>(cfg.seconds * rate / frames));
    std::vector<double> times(blocks);
    uint64_t blk = 0;
    int run = -1;
    bool ok = bestOfRuns(cfg, [&](Rep &r) {
        for (;; ++run) {  // run -1 is the warm-up pass
            double sum = 0;
            for (uint64_t i = 0; i < blocks; ++i, ++blk) {
                for (uint32_t l = 0; l < kCh; ++l) { ip[l] = sig.at(blk, l, frames); op[l] = outBuf.data() + size_t(l) * 4096; }
                const auto t0 = Clock::now();
                if (chain != nullptr && !graphRun(chain, chainLanes, frames, blk, sig, chainOut)) return false;
                N60AncLaneFeedProcess(feed, ip, op, kCh, frames);
                const auto t1 = Clock::now();
                times[i] = std::chrono::duration<double>(t1 - t0).count() / period;
                sum += times[i];
            }
            if (run < 0) continue;
            std::vector<double> sorted(times);
            std::sort(sorted.begin(), sorted.end());
            r = {sum / blocks, sorted[std::min<size_t>(sorted.size() - 1, static_cast<size_t>(0.999 * sorted.size()))], sorted.back()};
            ++run;
            return true;
        }
    }, cell);
    N60AncLaneFeedDestroy(feed);
    return ok;
}
#endif

// E20 S11: R24, the block FxLMS adaptation maths (two channels, the largest taps and path the product accepts) fed the
// decimated samples one host block produces. Offline compute, nothing reaches a device. Load = time / host buffer period.
bool timeFxlms(double rate, uint32_t frames, const Config &cfg, Cell &cell) {
    const uint32_t factor = N60AncDecimationFactor(rate);
    if (factor == 0) return false;
    N60BlockFxlmsConfig c = N60BlockFxlmsConfigDefault(rate / factor);
    c.taps = N60_FXLMS_MAX_BLOCK_TAPS;
    N60BlockFxlms *cores[2] = {N60BlockFxlmsCreate(&c), N60BlockFxlmsCreate(&c)};
    bool ok = cores[0] != nullptr && cores[1] != nullptr;
    if (ok) {
        std::vector<float> path(N60_FXLMS_MAX_PATH_TAPS);
        for (uint32_t i = 0; i < path.size(); ++i) path[i] = 0.5f * std::pow(0.97f, static_cast<float>(i)) * (i % 2 ? -1.0f : 1.0f);
        for (auto *core : cores) ok = ok && N60BlockFxlmsSetPath(core, path.data(), static_cast<uint32_t>(path.size()));
    }
    const uint32_t dec = std::max<uint32_t>(1, frames / factor);
    static const Signal sig;
    const double period = frames / rate;
    const uint64_t blocks = std::max<uint64_t>(32, static_cast<uint64_t>(cfg.seconds * rate / frames));
    std::vector<double> times(blocks);
    uint64_t blk = 0;
    int run = -1;
    ok = ok && bestOfRuns(cfg, [&](Rep &r) {
        for (;; ++run) {  // run -1 is the warm-up pass
            double sum = 0;
            for (uint64_t i = 0; i < blocks; ++i, ++blk) {
                const float *x = sig.at(blk, 0, dec), *e = sig.at(blk, 1, dec);
                const auto t0 = Clock::now();
                N60BlockFxlmsUpdate(cores[0], x, e, dec);
                N60BlockFxlmsUpdate(cores[1], e, x, dec);
                const auto t1 = Clock::now();
                times[i] = std::chrono::duration<double>(t1 - t0).count() / period;
                sum += times[i];
            }
            if (run < 0) continue;
            std::vector<double> sorted(times);
            std::sort(sorted.begin(), sorted.end());
            r = {sum / blocks, sorted[std::min<size_t>(sorted.size() - 1, static_cast<size_t>(0.999 * sorted.size()))], sorted.back()};
            ++run;
            return true;
        }
    }, cell);
    for (auto *core : cores) N60BlockFxlmsDestroy(core);
    return ok;
}

// ---- Results, JSON, gates ---------------------------------------------------------------------------------------

using Results = std::map<std::string, double>;

std::string key(const std::string &scn, double rate, const char *block, const char *metric) {
    char buf[96];
    std::snprintf(buf, sizeof buf, "%s/%.0f/%s/%s", scn.c_str(), rate, block, metric);
    return buf;
}

// Stage kinds ranked by total time per lane-sample, slowest first.
std::vector<n60_profile_entry> rankProfile(std::vector<n60_profile_entry> v) {
    std::sort(v.begin(), v.end(), [](const n60_profile_entry &a, const n60_profile_entry &b) {
        const double x = a.laneFrames ? double(a.ns) / double(a.laneFrames) : 0;
        const double y = b.laneFrames ? double(b.ns) / double(b.laneFrames) : 0;
        return x > y;
    });
    return v;
}

#ifdef N60_BENCH_PROFILE
bool profileAvailable() { return true; }
#else
bool profileAvailable() { return false; }
#endif

// E20 S10 (G4): worker threads for the parallel render, as the Apple host runs them minus Workgroups. The R2/R3 fade
// and mean budgets are judged on this critical path (the caller's time with workers), not on the single-thread run.
struct WorkerHost {
    n60_graph *g = nullptr;
    std::mutex m;
    std::condition_variable cv;
    std::atomic<uint64_t> epoch{0};
    std::atomic<bool> quit{false};
    std::vector<std::thread> threads;
    static void wake(void *ctx, uint32_t) {
        WorkerHost *h = static_cast<WorkerHost *>(ctx);
        { std::lock_guard<std::mutex> lk(h->m); h->epoch.fetch_add(1); }
        h->cv.notify_all();
    }
    void start(n60_graph *graph, uint32_t n) {
        g = graph;
        n60_graph_set_wake(g, &WorkerHost::wake, this);
        n60_graph_set_workers(g, n);
        for (uint32_t w = 1; w <= n; ++w) {
            threads.emplace_back([this, w] {
                uint64_t seen = 0;
                for (;;) {
                    {
                        std::unique_lock<std::mutex> lk(m);
                        cv.wait(lk, [&] { return quit.load() || epoch.load() != seen; });
                        if (quit.load()) return;
                        seen = epoch.load();
                    }
                    n60_graph_worker_run(g, w);
                }
            });
        }
    }
    void stop() {
        n60_graph_set_workers(g, 0);
        { std::lock_guard<std::mutex> lk(m); quit = true; }
        cv.notify_all();
        for (auto &t : threads) t.join();
        threads.clear();
        n60_graph_set_wake(g, nullptr, nullptr);
    }
};

// R12 / R12w (E23 S5a). Feeds zeros until the graph reports idle (seconds of audio on the R1 chain), then either times the settled
// rest (wake == false; S5e: after the control state has stopped settling) or times one non-zero block per repetition (wake == true, then re-enters idle for the next).
bool timeIdle(n60_graph *g, uint32_t lanes, double rate, uint32_t frames, const Config &cfg, Cell &cell, bool wake) {
    static const Signal sig;
    std::vector<float> outBuf(size_t(lanes) * 4096, 0.0f);
    std::vector<float> zeros(4096, 0.0f);
    const float *zp[kMaxLanes];
    float *op[kMaxLanes];
    for (uint32_t l = 0; l < lanes; ++l) { zp[l] = zeros.data(); op[l] = outBuf.data() + size_t(l) * 4096; }
    const double period = frames / rate;
    n60_graph_set_idle_policy(g, 1);
    auto zeroBlock = [&]() {
        const bool ok = n60_graph_process(g, zp, op, frames) == N60_STATUS_OK;
        n60_graph_collect(g);
        return ok;
    };
    auto enterIdle = [&]() {
        const uint64_t limit = static_cast<uint64_t>(120.0 * rate / frames) + 64;
        for (uint64_t i = 0; i < limit; ++i) {
            if (!zeroBlock()) return false;
            n60_idle_status st;
            std::memset(&st, 0, sizeof st);
            st.structSize = sizeof st;
            if (n60_graph_get_idle_status(g, &st) == N60_STATUS_OK && st.idle) return true;
        }
        n60_idle_status st;
        std::memset(&st, 0, sizeof st);
        st.structSize = sizeof st;
        n60_graph_get_idle_status(g, &st);
        std::fprintf(stderr, "idle bench at %.0f: graph never went idle (policy %u blockers 0x%x tail %llu hold %llu silent %llu refusedTail %llu)\n", rate,
                     st.policy, st.blockers, static_cast<unsigned long long>(st.tailFrames), static_cast<unsigned long long>(st.holdFrames),
                     static_cast<unsigned long long>(st.silentFrames), static_cast<unsigned long long>(st.refusedTail));
        return false;
    };
    if (!enterIdle()) return false;
    if (!wake) {  // E23 S5e: R12 is the settled rest (hours), after the settling stages have stopped
        for (uint64_t n = n60_graph_debug_idle_settle_frames(g) / frames + 1; n > 0; --n) {
            if (!zeroBlock()) return false;
        }
    }
    uint64_t blk = 0;
    if (wake) {
        return bestOfRuns(cfg, [&](Rep &r) {
            if (!enterIdle()) return false;
            const auto t0 = Clock::now();
            const bool ok = graphRun(g, lanes, frames, blk++, sig, outBuf);
            const auto t1 = Clock::now();
            if (!ok) return false;
            const double t = std::chrono::duration<double>(t1 - t0).count() / period;
            r = {t, t, t};
            return true;
        }, cell);
    }
    const uint64_t blocks = std::max<uint64_t>(32, static_cast<uint64_t>(cfg.seconds * rate / frames));
    std::vector<double> times(blocks);
    return bestOfRuns(cfg, [&](Rep &r) {
        double sum = 0;
        for (uint64_t i = 0; i < blocks; ++i) {
            const auto t0 = Clock::now();
            const bool ok = zeroBlock();
            const auto t1 = Clock::now();
            if (!ok) return false;
            times[i] = std::chrono::duration<double>(t1 - t0).count() / period;
            sum += times[i];
        }
        std::vector<double> sorted(times);
        std::sort(sorted.begin(), sorted.end());
        r = {sum / blocks, sorted[std::min<size_t>(sorted.size() - 1, static_cast<size_t>(0.999 * sorted.size()))], sorted.back()};
        return true;
    }, cell);
}

// R14 / R15 (E23 S6, G10). Publishes `d` again and again on the live graph (the rebuild options are the core defaults: 20 ms
// equal-power fade, no CPU budget) and times only the blocks that render while a rebuild is in flight: the block that adopts
// the new snapshot, the warm-up (both graphs render, the lazy FIR carry copies) and the fade. Each repetition covers at least
// `seconds` of such blocks and one whole rebuild. `publishMs` gets the mean wall time of n60_graph_publish (the control-thread
// snapshot build, FIR partitioning included), the cost G11 moves off the main actor.
bool timeRebuild(n60_graph *g, const n60_graph_desc *d, uint32_t lanes, double rate, uint32_t frames, const Config &cfg, Cell &cell, bool &finite,
                 double &publishMs) {
    static const Signal sig;
    std::vector<float> outBuf(size_t(lanes) * 4096, 0.0f);
    const double period = frames / rate;
    const uint64_t want = std::max<uint64_t>(32, static_cast<uint64_t>(cfg.seconds * rate / frames));
    const uint64_t limit = static_cast<uint64_t>(30.0 * rate / frames) + 64;  // one rebuild never lasts 30 s of audio
    uint64_t blk = 0;
    for (int i = 0; i < 64; ++i) if (!graphRun(g, lanes, frames, blk++, sig, outBuf)) return false;
    double pubSum = 0;
    uint64_t pubCount = 0;
    std::vector<double> times;
    finite = true;
    const bool ok = bestOfRuns(cfg, [&](Rep &r) {
        times.clear();
        double sum = 0;
        while (times.size() < want) {
            n60_rebuild_status before;
            std::memset(&before, 0, sizeof before);
            before.structSize = sizeof before;
            if (n60_graph_get_rebuild_status(g, &before) != N60_STATUS_OK) return false;
            const auto p0 = Clock::now();
            if (n60_graph_publish(g, d) != N60_STATUS_OK) return false;
            pubSum += std::chrono::duration<double>(Clock::now() - p0).count();
            ++pubCount;
            for (uint64_t n = 0;; ++n) {
                if (n > limit) { std::fprintf(stderr, "rebuild bench at %.0f: the rebuild never finished\n", rate); return false; }
                const auto t0 = Clock::now();
                const bool okBlock = graphRun(g, lanes, frames, blk++, sig, outBuf);
                const auto t1 = Clock::now();
                if (!okBlock) return false;
                const double t = std::chrono::duration<double>(t1 - t0).count() / period;
                times.push_back(t);
                sum += t;
                n60_rebuild_status st;
                std::memset(&st, 0, sizeof st);
                st.structSize = sizeof st;
                if (n60_graph_get_rebuild_status(g, &st) != N60_STATUS_OK) return false;
                if (st.state == 0) {
                    if (st.completed != before.completed + 1) { std::fprintf(stderr, "rebuild bench at %.0f: result %u\n", rate, st.lastResult); return false; }
                    break;
                }
            }
        }
        for (uint32_t l = 0; l < lanes; ++l) for (uint32_t i = 0; i < frames; ++i) if (!std::isfinite(outBuf[size_t(l) * 4096 + i])) finite = false;
        std::vector<double> sorted(times);
        std::sort(sorted.begin(), sorted.end());
        r = {sum / static_cast<double>(times.size()), sorted[std::min<size_t>(sorted.size() - 1, static_cast<size_t>(0.999 * sorted.size()))], sorted.back()};
        return true;
    }, cell);
    publishMs = pubCount != 0 ? 1e3 * pubSum / static_cast<double>(pubCount) : 0;
    return ok;
}

bool runCellPublish(const std::string &id, double rate, uint32_t frames, const Config &cfg, Cell &cell, bool &finite, std::vector<n60_profile_entry> *prof,
                    uint32_t workers, double &publishMs);

// R18 (E35 S3 part 5, G6): surround from two speakers. Each block renders an eight-channel interleaved capture to two ear
// signals with the capture-side virtual-speaker renderer (7.1, 20 ms early responses, an 80 ms late tail, the production
// split) and then runs the R17 canceller graph `g` on them, the order and thread the driver path uses.
bool timeSurround(n60_graph *g, double rate, uint32_t frames, const Config &cfg, Cell &cell, bool &finite) {
    n60_layout lay;
    if (n60_layout_standard(N60_LAYOUT_7_1, &lay) != N60_STATUS_OK) return false;
    const uint32_t ch = lay.channelCount;
    const uint32_t early = std::min<uint32_t>(N60_GRAPH_BINAURAL_MAX_TAPS, static_cast<uint32_t>(std::lround(0.020 * rate)));
    const uint32_t tail = static_cast<uint32_t>(std::lround(0.080 * rate));
    std::vector<float> e(size_t(ch) * 2 * early), t(size_t(ch) * 2 * tail);
    for (size_t i = 0; i < e.size(); ++i) e[i] = noise(i, 11) * 0.3f * static_cast<float>(std::exp(-4.0 * double(i % early) / early));
    for (size_t i = 0; i < t.size(); ++i) t[i] = noise(i, 12) * 0.02f * static_cast<float>(std::exp(-5.0 * double(i % tail) / tail));
    n60_binaural_profile p;
    std::memset(&p, 0, sizeof p);
    p.structSize = sizeof p;
    p.taps = early;
    p.orientations = 1;
    p.equalEarChannel = -1;
    p.responses = e.data();
    p.tailTaps = tail;
    p.tailResponses = t.data();
    n60_xtc_surround_options o;
    std::memset(&o, 0, sizeof o);
    o.struct_size = sizeof o;
    o.max_block_frames = std::max<uint32_t>(frames, 16u);
    o.sample_rate = rate;
    o.layout = &lay;
    o.profile = &p;
    o.peak_safe = 1;
    n60_xtc_surround *r = nullptr;
    if (n60_xtc_surround_create(&o, &r) != N60_STATUS_OK || r == nullptr) return false;
    std::vector<float> capture((size_t(1) << 16) * ch);
    for (size_t i = 0; i < capture.size(); ++i) capture[i] = noise(i, 13) * 0.25f;
    std::vector<float> ears(2u * 4096u), lanes(2u * 4096u), outBuf(2u * 4096u);
    const double period = frames / rate;
    const uint64_t blocks = std::max<uint64_t>(32, static_cast<uint64_t>(cfg.seconds * rate / frames));
    uint64_t blk = 0;
    const uint32_t strides[N60_XTC_SURROUND_MAX_CHANNELS] = {ch, ch, ch, ch, ch, ch, ch, ch, ch, ch, ch, ch, ch, ch, ch, ch};
    auto block = [&]() -> bool {
        const size_t at = ((blk++ * 509u) % ((size_t(1) << 16) - 4096u)) * ch;
        const float *in[N60_XTC_SURROUND_MAX_CHANNELS];
        for (uint32_t c = 0; c < ch; ++c) in[c] = capture.data() + at + c;
        n60_xtc_surround_process(r, in, strides, frames, ears.data());
        for (uint32_t i = 0; i < frames; ++i) { lanes[i] = ears[2u * i]; lanes[4096u + i] = ears[2u * i + 1u]; }
        const float *ip[2] = {lanes.data(), lanes.data() + 4096};
        float *op[2] = {outBuf.data(), outBuf.data() + 4096};
        const bool ok = n60_graph_process(g, ip, op, frames) == N60_STATUS_OK;
        n60_graph_collect(g);
        return ok;
    };
    bool ok = true;
    for (int i = 0; i < 64 && ok; ++i) ok = block();  // warm-up
    std::vector<double> times(blocks);
    finite = true;
    ok = ok && bestOfRuns(cfg, [&](Rep &rep) {
        double sum = 0;
        for (uint64_t i = 0; i < blocks; ++i) {
            const auto t0 = Clock::now();
            const bool fine = block();
            const auto t1 = Clock::now();
            if (!fine) return false;
            times[i] = std::chrono::duration<double>(t1 - t0).count() / period;
            sum += times[i];
        }
        for (uint32_t l = 0; l < 2; ++l) for (uint32_t i = 0; i < frames; ++i) if (!std::isfinite(outBuf[size_t(l) * 4096 + i])) finite = false;
        std::vector<double> sorted(times);
        std::sort(sorted.begin(), sorted.end());
        rep = {sum / blocks, sorted[std::min<size_t>(sorted.size() - 1, static_cast<size_t>(0.999 * sorted.size()))], sorted.back()};
        return true;
    }, cell);
    n60_xtc_surround_free(r);
    return ok;
}

bool runCell(const std::string &id, double rate, uint32_t frames, const Config &cfg, Cell &cell, bool &finite, std::vector<n60_profile_entry> *prof, uint32_t workers = 0) {
    double unusedPublishMs = 0;
    return runCellPublish(id, rate, frames, cfg, cell, finite, prof, workers, unusedPublishMs);
}

bool runCellPublish(const std::string &id, double rate, uint32_t frames, const Config &cfg, Cell &cell, bool &finite, std::vector<n60_profile_entry> *prof,
                    uint32_t workers, double &publishMs) {
    finite = true;
    if (id == "R24") return timeFxlms(rate, frames, cfg, cell);
    if (id == "R7") {
#ifdef N60_BENCH_ANC
        return timeAnc(rate, frames, cfg, cell);
#else
        return false;
#endif
    }
    if (id == "R10") {
#ifdef N60_BENCH_ANC
        Built cb;
        if (!buildScenario(id, rate, frames, cb)) return false;
        n60_graph *cg = nullptr;
        if (n60_graph_build(cb.finish(), &cg) != N60_STATUS_OK || cg == nullptr) return false;
        const bool done = timeAnc(rate, frames, cfg, cell, cg, cb.lanes);
        n60_graph_retire(cg);
        return done;
#else
        return false;
#endif
    }
    Built b;
    if (!buildScenario(id, rate, frames, b)) { std::fprintf(stderr, "scenario %s at %.0f: %s\n", id.c_str(), rate, b.why.c_str()); return false; }
    n60_graph *g = nullptr;
    const n60_graph_desc *d = b.layoutGraph ? &b.desc : b.finish();
    const n60_status s = n60_graph_build(d, &g);
    if (s != N60_STATUS_OK || g == nullptr) { std::fprintf(stderr, "scenario %s at %.0f: build status %d\n", id.c_str(), rate, static_cast<int>(s)); return false; }
    if (id == "R12" || id == "R12w") {
        const bool done = timeIdle(g, b.lanes, rate, frames, cfg, cell, id == "R12w");
        n60_graph_retire(g);
        return done;
    }
    if (id == "R18") {
        const bool done = timeSurround(g, rate, frames, cfg, cell, finite);
        n60_graph_retire(g);
        return done;
    }
    if (id == "R14" || id == "R15" || id == "R16") {
        const bool done = timeRebuild(g, d, b.lanes, rate, frames, cfg, cell, finite, publishMs);
        n60_graph_retire(g);
        return done;
    }
    WorkerHost host;
    if (workers != 0) host.start(g, workers);
    gFedLanes = id == "R19" ? 2u : 64u;
    const bool ok = (id == "R19" && gResetEvery != 0) ? timeReset(g, b.lanes, rate, frames, cfg, cell, finite)
                                                      : timeGraph(g, b.lanes, rate, frames, cfg, cell, finite);
    // The profile pass runs while the workers are still up when asked with workers: a parallel phase is timed whole on the
    // calling thread, so the rows are the critical path per stage kind.
    const bool profWithWorkers = workers != 0;
    if (!profWithWorkers || prof == nullptr) { if (workers != 0) host.stop(); }
    if (ok && prof != nullptr && profileAvailable()) {
        profReset();
        Config one = cfg;
        one.runs = 1;
        Cell scratch;
        bool f2;
        timeGraph(g, b.lanes, rate, frames, one, scratch, f2);
        n60_profile_entry e[64];
        const uint32_t n = profRead(e, 64);
        prof->assign(e, e + n);
    }
    if (profWithWorkers && prof != nullptr) host.stop();
    gFedLanes = 64;
    n60_graph_retire(g);
    return ok;
}

void writeJson(const std::string &path, const Results &r, const Config &cfg) {
    std::ostringstream o;
    o << "{\n  \"schema\": 1,\n  \"seconds\": " << cfg.seconds << ",\n  \"runs\": " << cfg.runs << ",\n  \"results\": {\n";
    size_t i = 0;
    for (const auto &kv : r) {
        char buf[160];
        std::snprintf(buf, sizeof buf, "    \"%s\": %.6g%s\n", kv.first.c_str(), kv.second, ++i < r.size() ? "," : "");
        o << buf;
    }
    o << "  }\n}\n";
    if (path.empty()) { std::fputs(o.str().c_str(), stdout); return; }
    std::ofstream f(path);
    f << o.str();
}

// Reads every "key": number pair of a JSON file (nested objects flatten; other values are skipped).
bool readFlat(const std::string &path, Results &out) {
    std::ifstream f(path);
    if (!f) return false;
    std::stringstream ss;
    ss << f.rdbuf();
    const std::string s = ss.str();
    size_t i = 0;
    while ((i = s.find('"', i)) != std::string::npos) {
        const size_t e = s.find('"', i + 1);
        if (e == std::string::npos) break;
        const std::string k = s.substr(i + 1, e - i - 1);
        size_t p = e + 1;
        while (p < s.size() && (s[p] == ' ' || s[p] == '\n' || s[p] == '\t' || s[p] == '\r')) ++p;
        if (p < s.size() && s[p] == ':') {
            ++p;
            char *end = nullptr;
            const double v = std::strtod(s.c_str() + p, &end);
            if (end != s.c_str() + p) out[k] = v;
        }
        i = e + 1;
    }
    return true;
}

struct Gate {
    int fails = 0, warns = 0;
};

// Baseline gate: every */mean key present in both. Fail above kBaselineFail, warn above 1.2x.
constexpr double kBaselineFail = 1.5;

// E1 nightly health (3 Dec 2026): a cell is measured again in the retry passes when it is over its budget or over the
// baseline fail ratio. Before this only budget breaches were retried, so after four hours of XCTest one burst of runner
// contention on any one of about 240 cells failed the nightly, a different cell each attempt.
bool cellNeedsRetry(const Results &res, const Results &base, const Config &cc, const std::string &km, const std::string &kp) {
    const auto m = res.find(km);
    if (m == res.end()) return false;
    const auto p = res.find(kp);
    if (cc.limMean > 0 && m->second > cc.limMean) return true;
    if (cc.limP999 > 0 && p != res.end() && p->second > cc.limP999) return true;
    const auto b = base.find(km);
    return b != base.end() && b->second > 0 && m->second / b->second > kBaselineFail;
}

Gate compareBaseline(const Results &cur, const Results &base) {
    Gate g;
    for (const auto &kv : cur) {
        if (kv.first.size() < 5 || kv.first.compare(kv.first.size() - 5, 5, "/mean") != 0) continue;
        auto it = base.find(kv.first);
        if (it == base.end() || it->second <= 0) continue;
        const double ratio = kv.second / it->second;
        if (ratio > kBaselineFail) { std::printf("FAIL %s: %.4g vs baseline %.4g (%.2fx)\n", kv.first.c_str(), kv.second, it->second, ratio); ++g.fails; }
        else if (ratio > 1.2) { std::printf("WARN %s: %.4g vs baseline %.4g (%.2fx)\n", kv.first.c_str(), kv.second, it->second, ratio); ++g.warns; }
    }
    return g;
}

// E35 S3 (G7, G14): the scenarios whose 16-frame "tiny" row is judged as well. R17 at every rate; R18 up to 192 kHz,
// since above it the product folds instead of rendering at a buffer under 32 frames (ProgramSurroundDecision,
// minimumBufferFramesAbove192k), so its 352.8 and 384 kHz tiny rows are reported only.
bool tinyJudgedFor(const std::string &scn, double rate) { return scn == "R17" || (scn == "R18" && rate <= 192000.5); }

// E14 S4 (G11): the scenarios whose "reset" row (a ref-size block that starts with a history reset) is judged like "ref".
bool resetJudgedFor(const std::string &scn) { return scn == "R19"; }
// E35 G19: above 192 kHz R18 also runs a 32-frame "small" block, the smallest output buffer at which the product renders
// surround from two speakers there (ProgramSurroundDecision.minimumBufferFramesAbove192k, 32). The row is judged with the
// R18 budget, so the nightly enforces that threshold instead of inferring it from the 16-frame rows.
constexpr uint32_t kR18SmallFrames = 32;
bool smallRowFor(const std::string &scn, double rate) { return scn == "R18" && rate > 192000.5; }

// Budget gate on the "ref" rows: budgets.json holds "<scenario>/mean", "<scenario>/p999" and "<scenario>/fade2x" (twice the
// mean must fit). R4a and R4b share R4's entry. Breaches are warnings unless enforce.
Gate compareBudgets(const Results &cur, const Results &bud, bool enforce) {
    Gate g;
    for (const auto &kv : cur) {
        const size_t a = kv.first.find('/'), b = kv.first.find('/', a + 1), c = kv.first.find('/', b + 1);
        if (c == std::string::npos) continue;
        std::string scn = kv.first.substr(0, a);
        // R2 and R3 are judged on the critical path with workers ("refw", E20 S10); the others on the single-thread "ref" row.
        // E35 S3 (G7, G14): R17, and R18 up to 192 kHz, are judged on the "tiny" 16-frame row as well, where the
        // partition-completing callback is a large share of the block (tinyJudgedFor).
        const char *judged = (scn == "R2" || scn == "R3") ? "refw" : "ref";
        const double rowRate = std::atof(kv.first.substr(a + 1, b - a - 1).c_str());
        const bool tinyJudged = kv.first.compare(b + 1, c - b - 1, "tiny") == 0 && tinyJudgedFor(scn, rowRate);
        const bool smallJudged = kv.first.compare(b + 1, c - b - 1, "small") == 0 && smallRowFor(scn, rowRate);  // E35 G19
        const bool resetJudged = kv.first.compare(b + 1, c - b - 1, "reset") == 0 && resetJudgedFor(scn);
        if (!tinyJudged && !smallJudged && !resetJudged && kv.first.compare(b + 1, c - b - 1, judged) != 0) continue;
        const std::string metric = kv.first.substr(c + 1);
        if (scn == "R4a" || scn == "R4b") scn = "R4";
        double limit = 0, value = kv.second;
        // E23 S5a: R12 is judged against R1 of the same rate (mean at most 10%), R12w against R1 (p99.9 no worse).
        if (scn == "R12" || scn == "R12w") {
            const std::string r1 = "R1" + kv.first.substr(a);
            const std::string metric2 = kv.first.substr(c + 1);
            auto ref = cur.find(r1);
            if (ref != cur.end() && ((scn == "R12" && metric2 == "mean") || (scn == "R12w" && metric2 == "p999"))) {
                const double lim = scn == "R12" ? 0.1 * ref->second : ref->second;
                if (value > lim) {
                    std::printf("%s %s: %.4g over its R1 limit %.4g\n", enforce ? "FAIL" : "WARN(budget)", kv.first.c_str(), value, lim);
                    enforce ? ++g.fails : ++g.warns;
                }
            }
            continue;
        }
        // E23 S7a: R13s (steps 2 and 3 shed) must cost less than R13 (the same chain running) at the same rate: mean, ref row.
        if (scn == "R13s" || scn == "R13") {
            if (scn == "R13s" && metric == "mean") {
                auto on = cur.find("R13" + kv.first.substr(a));
                if (on != cur.end() && !(value < on->second)) {
                    std::printf("%s %s: %.4g not below R13 %.4g\n", enforce ? "FAIL" : "WARN(budget)", kv.first.c_str(), value, on->second);
                    enforce ? ++g.fails : ++g.warns;
                }
            }
            continue;
        }
        auto it = bud.find(scn + "/" + metric);
        if (it != bud.end() && (metric == "mean" || metric == "p999")) limit = it->second;
        if (metric == "mean") {
            auto f = bud.find(scn + "/fade2x");
            if (f != bud.end() && 2.0 * value > f->second) {
                std::printf("%s %s: 2x mean %.4g over the fade budget %.4g\n", enforce ? "FAIL" : "WARN(budget)", kv.first.c_str(), 2.0 * value, f->second);
                enforce ? ++g.fails : ++g.warns;
            }
        }
        if (limit > 0 && value > limit) {
            std::printf("%s %s: %.4g over budget %.4g\n", enforce ? "FAIL" : "WARN(budget)", kv.first.c_str(), value, limit);
            enforce ? ++g.fails : ++g.warns;
        }
    }
    return g;
}

// G33: the budgets a cell is judged on, so bestOfRuns can stop at the first repetition under them. The mean limit is the
// tighter of the mean budget and half the fade budget, as compareBudgets applies both.
void cellLimits(Config &cfg, const Results &bud, std::string scn) {
    if (scn == "R4a" || scn == "R4b") scn = "R4";
    auto m = bud.find(scn + "/mean"), p = bud.find(scn + "/p999"), f = bud.find(scn + "/fade2x");
    cfg.limMean = m != bud.end() ? m->second : 0;
    if (f != bud.end() && (cfg.limMean <= 0 || f->second / 2 < cfg.limMean)) cfg.limMean = f->second / 2;
    cfg.limP999 = p != bud.end() ? p->second : 0;
}

// ---- Self-test ------------------------------------------------------------------------------------------------

int selfFailures = 0;
#define SELF(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "SELF-TEST FAIL %s:%d: ", __FILE__, __LINE__); std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); ++selfFailures; } } while (0)

int selfTest() {
    // 1. A synthetic stage of known cost is ranked first.
    std::vector<n60_profile_entry> v(3);
    std::memset(v.data(), 0, v.size() * sizeof(n60_profile_entry));
    v[0] = {3, 0, 1000, 10, 100, 100};    // 10 ns per lane-sample
    v[1] = {9, 0, 900000, 10, 100, 100};  // known-expensive: 9000 ns per lane-sample
    v[2] = {5, 0, 5000, 10, 100, 100};
    auto ranked = rankProfile(v);
    SELF(ranked[0].kind == 9 && ranked[1].kind == 5 && ranked[2].kind == 3, "synthetic stage not ranked first");

    // 2. The gate fails on a doctored baseline, warns in the middle band and passes on equal numbers.
    Results cur = {{"R1/48000/ref/mean", 0.30}, {"R1/48000/ref/p999", 0.4}};
    Results same = {{"R1/48000/ref/mean", 0.30}};
    Results doctored = {{"R1/48000/ref/mean", 0.10}};
    Results mid = {{"R1/48000/ref/mean", 0.30 / 1.3}};
    SELF(compareBaseline(cur, same).fails == 0 && compareBaseline(cur, same).warns == 0, "equal baseline must pass");
    SELF(compareBaseline(cur, doctored).fails == 1, "doctored baseline must fail");
    SELF(compareBaseline(cur, mid).fails == 0 && compareBaseline(cur, mid).warns == 1, "1.3x must warn only");
    Results bud = {{"R1/mean", 0.25}, {"R1/p999", 0.5}, {"R1/fade2x", 0.5}};
    SELF(compareBudgets(cur, bud, true).fails == 2, "0.30 mean must break the 0.25 budget and the 0.5 fade rule");
    SELF(compareBudgets(cur, bud, false).fails == 0, "budget breaches only warn without --enforce-budgets");
    // R2 is judged on the worker row only: a single-thread breach is ignored, a worker-row breach fails when enforcing.
    Results r2 = {{"R2/48000/ref/mean", 0.9}, {"R2/48000/refw/mean", 0.3}};
    Results r2bad = {{"R2/48000/ref/mean", 0.3}, {"R2/48000/refw/mean", 0.9}};
    Results bud2 = {{"R2/mean", 0.5}, {"R2/fade2x", 0.8}};
    {  // E23 S5a: R12 mean at most 10% of R1, R12w p99.9 no worse than R1 (relative rows, no budgets.json entry)
        Results idleOk = {{"R1/48000/ref/mean", 0.2}, {"R1/48000/ref/p999", 0.3}, {"R12/48000/ref/mean", 0.019}, {"R12w/48000/ref/p999", 0.3}};
        Results idleBad = {{"R1/48000/ref/mean", 0.2}, {"R1/48000/ref/p999", 0.3}, {"R12/48000/ref/mean", 0.021}, {"R12w/48000/ref/p999", 0.31}};
        SELF(compareBudgets(idleOk, Results(), true).fails == 0, "R12 and R12w inside their R1 limits must pass");
        SELF(compareBudgets(idleBad, Results(), true).fails == 2, "R12 over 10%% of R1 and R12w over R1 must fail");
    }
    {  // E23 S6: R14 (rebuild in progress on the R1 chain) is judged on its own mean budget from budgets.json
        Results rebuildOk = {{"R14/48000/ref/mean", 0.7}};
        Results rebuildBad = {{"R14/48000/ref/mean", 0.85}};
        Results bud14 = {{"R14/mean", 0.8}};
        SELF(compareBudgets(rebuildOk, bud14, true).fails == 0, "an R14 mean under 0.8 must pass");
        SELF(compareBudgets(rebuildBad, bud14, true).fails == 1, "an R14 mean over 0.8 must fail");
    }
    {  // E23 S7a: R13s mean below R13 mean (relative rows, no budgets.json entry)
        Results shedOk = {{"R13/48000/ref/mean", 0.5}, {"R13s/48000/ref/mean", 0.3}};
        Results shedBad = {{"R13/48000/ref/mean", 0.3}, {"R13s/48000/ref/mean", 0.3}};
        SELF(compareBudgets(shedOk, Results(), true).fails == 0, "R13s below R13 must pass");
        SELF(compareBudgets(shedBad, Results(), true).fails == 1, "R13s not below R13 must fail");
    }
    {  // E35 S3 (G7): R17 is judged on the reference row and on the 16-frame tiny row; its stress row is not judged.
        Results bud17 = {{"R17/mean", 0.25}, {"R17/p999", 0.5}};
        Results tinyOk = {{"R17/384000/ref/p999", 0.05}, {"R17/384000/tiny/p999", 0.3}, {"R17/384000/stress/p999", 0.9}};
        Results tinyBad = {{"R17/384000/ref/p999", 0.05}, {"R17/384000/tiny/p999", 0.53}};
        SELF(compareBudgets(tinyOk, bud17, true).fails == 0, "R17 tiny p99.9 under 0.5 passes; the stress row is not judged");
        SELF(compareBudgets(tinyBad, bud17, true).fails == 1, "R17 tiny p99.9 over 0.5 must fail");
    }
    {  // E35 S3 (G14): R18's tiny row is judged up to 192 kHz; above it the product folds below 32 frames.
        Results bud18 = {{"R18/mean", 0.5}, {"R18/p999", 0.8}};
        Results low = {{"R18/192000/tiny/p999", 0.85}};
        Results high = {{"R18/384000/tiny/p999", 0.85}};
        SELF(compareBudgets(low, bud18, true).fails == 1, "R18 tiny p99.9 over 0.8 at 192 kHz must fail");
        SELF(compareBudgets(high, bud18, true).fails == 0, "R18 tiny row at 384 kHz is reported, not judged");
        // E35 G19: the 32-frame small row above 192 kHz is judged with the same budget.
        Results smallBad = {{"R18/384000/small/p999", 0.85}};
        Results smallOk = {{"R18/352800/small/p999", 0.7}, {"R18/352800/small/mean", 0.4}};
        SELF(compareBudgets(smallBad, bud18, true).fails == 1, "R18 small p99.9 over 0.8 at 384 kHz must fail");
        SELF(compareBudgets(smallOk, bud18, true).fails == 0, "R18 small row under its budget passes");
        SELF(smallRowFor("R18", 352800) && !smallRowFor("R18", 192000) && !smallRowFor("R17", 384000), "small row only for R18 above 192 kHz");
    }
    {  // E14 S4 (G7, G11): R19 is judged on its ref and reset rows; its tiny row is reported only.
        Results bud19 = {{"R19/mean", 0.25}, {"R19/p999", 0.5}};
        Results ok = {{"R19/384000/ref/p999", 0.3}, {"R19/384000/reset/p999", 0.3}, {"R19/384000/tiny/p999", 5.5}};
        Results bad = {{"R19/384000/reset/p999", 0.6}, {"R19/384000/reset/mean", 0.3}};
        SELF(compareBudgets(ok, bud19, true).fails == 0, "R19 ref and reset rows under budget pass; the tiny row is not judged");
        SELF(compareBudgets(bad, bud19, true).fails == 2, "R19 reset row over the mean and p99.9 budgets must fail");
    }
    SELF(compareBudgets(r2, bud2, true).fails == 0, "R2 single-thread row is not the judged row");
    SELF(compareBudgets(r2bad, bud2, true).fails == 2, "R2 worker row over the mean and fade budgets fails");

    // 2b. G33 best-of-runs: one slow repetition among fast ones passes, every repetition slow fails.
    {
        Config bc;
        bc.limMean = 0.5;
        bc.limP999 = 0;
        const Results budR3 = {{"R3/mean", 0.5}};
        auto gate = [&](const std::vector<double> &reps, int &used) {
            Cell c;
            used = 0;
            bestOfRuns(bc, [&](Rep &r) { r = {reps[std::min<size_t>(used, reps.size() - 1)], 0.0, 0.0}; ++used; return true; }, c);
            return compareBudgets({{"R3/384000/refw/mean", c.mean}}, budR3, true).fails;
        };
        int used = 0;
        SELF(gate({0.9, 0.2, 0.2}, used) == 0 && used == 2, "one slow repetition among fast ones must pass (used %d)", used);
        SELF(gate({0.9}, used) == 1 && used == bc.gateRuns, "all slow repetitions must fail after %d runs (used %d)", bc.gateRuns, used);
        SELF(gate({0.3}, used) == 0 && used == 1, "a repetition under budget stops early (used %d)", used);
        bc.limMean = 0;  // an ungated cell runs every repetition and still reports the minimum
        SELF(gate({0.9, 0.2, 0.9, 0.9, 0.9}, used) == 0 && used == bc.runs, "ungated cell runs all %d repetitions (used %d)", bc.runs, used);
    }

    // 2c. Retry passes: a cell over the baseline fail ratio is measured again even without a budget (stress rows included);
    // a cell at or under it, or with no baseline entry, is not; a budget breach still is.
    {
        Config none;
        const Results base = {{"R1/48000/stress/mean", 0.10}, {"R1/48000/ref/mean", 0.10}};
        const Results slow = {{"R1/48000/stress/mean", 0.16}, {"R1/48000/stress/p999", 0.2}};
        const Results ok = {{"R1/48000/stress/mean", 0.14}, {"R1/48000/stress/p999", 0.2}};
        SELF(cellNeedsRetry(slow, base, none, "R1/48000/stress/mean", "R1/48000/stress/p999"), "1.6x over baseline must be retried");
        SELF(!cellNeedsRetry(ok, base, none, "R1/48000/stress/mean", "R1/48000/stress/p999"), "1.4x must not be retried");
        SELF(!cellNeedsRetry(slow, Results(), none, "R1/48000/stress/mean", "R1/48000/stress/p999"), "no baseline entry, no budget: no retry");
        Config lim;
        lim.limMean = 0.12;
        SELF(cellNeedsRetry(ok, Results(), lim, "R1/48000/stress/mean", "R1/48000/stress/p999"), "over the mean budget must be retried");
        lim.limMean = 0;
        lim.limP999 = 0.15;
        SELF(cellNeedsRetry(ok, Results(), lim, "R1/48000/stress/mean", "R1/48000/stress/p999"), "over the p99.9 budget must be retried");
        SELF(!cellNeedsRetry(ok, base, none, "R9/48000/ref/mean", "R9/48000/ref/p999"), "a cell with no result is not retried");
    }

    // 3. Flat JSON round trip.
    writeJson("n60_bench_selftest.json", cur, Config());
    Results back;
    SELF(readFlat("n60_bench_selftest.json", back) && back["R1/48000/ref/mean"] == 0.30, "json round trip");
    std::remove("n60_bench_selftest.json");

    // 4. Every scenario builds, runs and stays finite at all eight rates (both blocks for the cheap ones).
    Config cfg;
    cfg.seconds = 0.01;
    cfg.runs = 1;
    for (const char *id : kScenarioIds) {
        if (std::strcmp(id, "R7") == 0 || std::strcmp(id, "R10") == 0) {
#ifndef N60_BENCH_ANC
            continue;
#endif
        }
        for (double rate : kRates) {
            Cell cell;
            bool finite = true;
            const bool ok = runCell(id, rate, refFrames(rate), cfg, cell, finite, nullptr);
            SELF(ok && finite && cell.mean > 0, "scenario %s at %.0f did not run (ok %d finite %d)", id, rate, ok, finite);
            if (std::strcmp(id, "R1") == 0 || std::strcmp(id, "R6") == 0) {
                const bool ok2 = runCell(id, rate, refFrames(rate) / 4, cfg, cell, finite, nullptr);
                SELF(ok2 && finite, "scenario %s stress block at %.0f", id, rate);
            }
        }
    }

    // 5. With a profile build, the long FIR is ranked above every other stage in R4a.
    if (profileAvailable()) {
        std::vector<n60_profile_entry> prof;
        Cell cell;
        bool finite;
        runCell("R4a", 48000, 128, cfg, cell, finite, &prof);
        auto r = rankProfile(prof);
        SELF(!r.empty() && r[0].kind == N60_STAGE_FIR, "profile: long FIR must rank first (got kind %u)", r.empty() ? 0u : r[0].kind);
    } else {
        std::puts("self-test: product build (no profile symbols), profile ranking skipped");
    }
    std::puts(selfFailures == 0 ? "n60_bench self-test: all checks passed" : "n60_bench self-test: FAILED");
    return selfFailures == 0 ? 0 : 1;
}

std::vector<std::string> split(const std::string &s) {
    std::vector<std::string> v;
    std::stringstream ss(s);
    std::string t;
    while (std::getline(ss, t, ',')) if (!t.empty()) v.push_back(t);
    return v;
}

}  // namespace

int main(int argc, char **argv) {
    Config cfg;
    for (int i = 1; i < argc; ++i) {
        const std::string a = argv[i];
        auto next = [&]() -> std::string { return i + 1 < argc ? argv[++i] : std::string(); };
        if (a == "--out") cfg.out = next();
        else if (a == "--baseline") cfg.baseline = next();
        else if (a == "--budgets") cfg.budgets = next();
        else if (a == "--seconds") cfg.seconds = std::atof(next().c_str());
        else if (a == "--runs") cfg.runs = std::max(1, std::atoi(next().c_str()));
        else if (a == "--rates") { cfg.rates.clear(); for (auto &t : split(next())) cfg.rates.push_back(std::atof(t.c_str())); }
        else if (a == "--scenarios") cfg.scenarios = split(next());
        else if (a == "--profile") cfg.profile = true;
        else if (a == "--profile-only") { cfg.profile = cfg.profileOnly = true; }
        else if (a == "--workers") cfg.workers = static_cast<uint32_t>(std::max(0, std::atoi(next().c_str())));
        else if (a == "--retry-passes") cfg.retryPasses = std::max(0, std::atoi(next().c_str()));
        else if (a == "--enforce-budgets") cfg.enforceBudgets = true;
        else if (a == "--self-test") cfg.selfTest = true;
        else { std::fprintf(stderr, "unknown argument %s\n", a.c_str()); return 2; }
    }
    if (cfg.selfTest) return selfTest();
    if (cfg.profileOnly) { cfg.runs = 1; cfg.seconds = std::min(cfg.seconds, 0.05); }  // timing is not reported; the hooks distort it
    if (cfg.profile && !profileAvailable()) std::fputs("note: --profile needs libn60core built with -DN60_GRAPH_PROFILE and the harness with -DN60_BENCH_PROFILE; skipped\n", stderr);

    Results res;
    int errors = 0;
    Results budIn;  // read early: the budgeted cells use it to know when a repetition is good enough (G33)
    if (!cfg.budgets.empty()) readFlat(cfg.budgets, budIn);
    Results baseIn;  // read early too: cells over the baseline fail ratio get the retry passes
    const bool haveBase = !cfg.baseline.empty() && readFlat(cfg.baseline, baseIn);
    for (const std::string &id : cfg.scenarios) {
#ifndef N60_BENCH_ANC
        if (id == "R7" || id == "R10") { std::fputs("note: R7 and R10 need -DN60_BENCH_ANC and the ANC objects; skipped\n", stderr); continue; }
#endif
        for (double rate : cfg.rates) {
            // R17 and R18 also run a 16-frame "tiny" block (E35 G7): the smallest buffer Core Audio offers at high rates.
            // R17's tiny row is judged, and R18's up to 192 kHz (tinyJudgedFor; the BINAURAL stage spreads its partition
            // work since G14).
            // E35 G19: R18 above 192 kHz adds the judged 32-frame "small" block (smallRowFor).
            // R19 has a fourth, "reset" row (E14 G11): ref-size blocks that each start with a history reset.
            const int blockKinds = cfg.profileOnly ? 1 : (id == "R19" || smallRowFor(id, rate)) ? 4 : (id == "R17" || id == "R18" ? 3 : 2);
            for (int blockKind = 0; blockKind < blockKinds; ++blockKind) {
                const uint32_t frames = blockKind == 0 || (blockKind == 3 && id == "R19") ? refFrames(rate) : blockKind == 1 ? refFrames(rate) / 4 : blockKind == 2 ? 16u : kR18SmallFrames;
                const char *label = blockKind == 0 ? "ref" : blockKind == 1 ? "stress" : blockKind == 2 ? "tiny" : id == "R19" ? "reset" : "small";
                Cell cell;
                bool finite = true;
                std::vector<n60_profile_entry> prof;
                Config cc = cfg;
                if ((blockKind == 0 && id != "R2" && id != "R3") || (blockKind == 2 && tinyJudgedFor(id, rate)) ||
                    (blockKind == 3 && (resetJudgedFor(id) || smallRowFor(id, rate)))) cellLimits(cc, budIn, id);
                double publishMs = 0;
                gResetEvery = (blockKind == 3 && id == "R19") ? 16u : 0u;
                const bool ran = runCellPublish(id, rate, frames, cc, cell, finite, (cfg.profile && blockKind == 0) ? &prof : nullptr, 0, publishMs);
                gResetEvery = 0;
                if (!ran) {
                    std::fprintf(stderr, "scenario %s rate %.0f %s block did not run\n", id.c_str(), rate, label);
                    ++errors;
                    continue;
                }
                if (!finite) { std::fprintf(stderr, "scenario %s rate %.0f: non-finite output\n", id.c_str(), rate); ++errors; }
                if (!cfg.profileOnly) {
                    res[key(id, rate, label, "mean")] = cell.mean;
                    res[key(id, rate, label, "p999")] = cell.p999;
                    res[key(id, rate, label, "max")] = cell.max;
                    if (id == "R14" || id == "R15" || id == "R16") res[key(id, rate, label, "publish_ms")] = publishMs;  // E23 S6: control-thread build time
                }
                std::printf("%-4s %7.0f Hz %-6s %4u frames  mean %6.2f%%  p99.9 %6.2f%%  max %6.2f%%", id.c_str(), rate, label, frames,
                            100 * cell.mean, 100 * cell.p999, 100 * cell.max);
                if (id == "R14" || id == "R15" || id == "R16") std::printf("  publish %.2f ms", publishMs);
                std::printf("\n");
                for (const auto &e : prof) {
                    if (e.laneFrames == 0) continue;
                    char k[96];
                    std::snprintf(k, sizeof k, "%s/%.0f/prof/%u", id.c_str(), rate, e.kind);
                    res[k] = double(e.ns) / double(e.laneFrames);
                }
            }
        }
    }
    // E20 S10 (G4): the critical path with workers, reference block only, for the scenarios whose budget is judged there.
    if (cfg.workers != 0 && (!cfg.profileOnly || cfg.profile)) {
        for (const std::string &id : cfg.scenarios) {
            if (id != "R2" && id != "R3") continue;
            for (double rate : cfg.rates) {
                Cell cell;
                bool finite = true;
                const uint32_t frames = refFrames(rate);
                std::vector<n60_profile_entry> wprof;
                Config cc = cfg;
                cellLimits(cc, budIn, id);
                if (!runCell(id, rate, frames, cc, cell, finite, cfg.profile ? &wprof : nullptr, cfg.workers) || !finite) {
                    std::fprintf(stderr, "scenario %s rate %.0f with %u workers did not run\n", id.c_str(), rate, cfg.workers);
                    ++errors;
                    continue;
                }
                if (!cfg.profileOnly) {
                    res[key(id, rate, "refw", "mean")] = cell.mean;
                    res[key(id, rate, "refw", "p999")] = cell.p999;
                    res[key(id, rate, "refw", "max")] = cell.max;
                }
                for (const auto &e : wprof) {  // critical-path ns per lane-sample by stage kind, with workers
                    if (e.laneFrames == 0) continue;
                    char k[96];
                    std::snprintf(k, sizeof k, "%s/%.0f/profw/%u", id.c_str(), rate, e.kind);
                    res[k] = double(e.ns) / double(e.laneFrames);
                    std::printf("   profw kind %2u: %8.2f ns/lane-sample, %6.1f ns/frame (critical path)\n", e.kind, double(e.ns) / double(e.laneFrames), double(e.ns) / double(e.frames));
                }
                std::printf("%-4s %7.0f Hz %-6s %4u frames  mean %6.2f%%  p99.9 %6.2f%%  max %6.2f%%  (%u workers)\n", id.c_str(), rate, "refw", frames,
                            100 * cell.mean, 100 * cell.p999, 100 * cell.max, cfg.workers);
            }
        }
    }
    // G33: runner contention comes in bursts longer than one cell's repetitions, so cells still over a budget, or over the
    // baseline fail ratio, after the sweep are measured again in later passes (a pause between them) and keep their best.
    // A real regression slows every pass and still fails.
    if ((!cfg.budgets.empty() || haveBase) && !cfg.profileOnly) {
        for (int pass = 1; pass <= cfg.retryPasses; ++pass) {
            bool any = false;
            for (const std::string &id : cfg.scenarios) {
                const bool w = (id == "R2" || id == "R3");
                for (double rate : cfg.rates) {
                    for (const char *label : {"ref", "stress", "refw", "tiny", "small", "reset"}) {
                        const bool isW = std::strcmp(label, "refw") == 0, isStress = std::strcmp(label, "stress") == 0;
                        const bool isTiny = std::strcmp(label, "tiny") == 0;  // R17, R18 (E35 G7, G6) and R19 (E14 G5, reported only)
                        const bool isReset = std::strcmp(label, "reset") == 0;  // R19 only (E14 G11), judged like ref
                        if (isW && (!w || cfg.workers == 0)) continue;
                        Config cc = cfg;
                        // Limits as in the sweep: budgets judge the ref row (the refw row for R2 and R3, and the tiny row
                        // too where tinyJudgedFor), never stress.
                        if (!isStress && (isW || !w) && (!isTiny || tinyJudgedFor(id, rate)) && (!isReset || resetJudgedFor(id))) cellLimits(cc, budIn, id);
                        const std::string km = key(id, rate, label, "mean"), kp = key(id, rate, label, "p999");
                        if (!res.count(kp) || !cellNeedsRetry(res, baseIn, cc, km, kp)) continue;
                        if (!any) { std::this_thread::sleep_for(std::chrono::seconds(3)); any = true; }
                        const uint32_t frames = isTiny ? 16u : std::strcmp(label, "small") == 0 ? kR18SmallFrames : isStress ? refFrames(rate) / 4 : refFrames(rate);
                        Cell cell;
                        bool finite = true;
                        gResetEvery = isReset ? 16u : 0u;
                        const bool ran = runCell(id, rate, frames, cc, cell, finite, nullptr, isW ? cfg.workers : 0);
                        gResetEvery = 0;
                        if (!ran || !finite) continue;
                        std::printf("%-4s %7.0f Hz %-6s retry %d: mean %6.2f%% (was %6.2f%%)  p99.9 %6.2f%% (was %6.2f%%)\n", id.c_str(), rate, label, pass,
                                    100 * cell.mean, 100 * res[km], 100 * cell.p999, 100 * res[kp]);
                        res[km] = std::min(res[km], cell.mean);
                        res[kp] = std::min(res[kp], cell.p999);
                    }
                }
            }
            if (!any) break;
        }
    }
    // E20 S10 (G6): enforcing needs R7 (ANC lane feed) in the JSON, so a workflow build that lost -DN60_BENCH_ANC fails loudly.
    if (cfg.enforceBudgets) {
        for (const std::string &id : cfg.scenarios) {
            if (id != "R7") continue;
            bool have = false;
            for (const auto &kv : res) if (kv.first.compare(0, 3, "R7/") == 0) have = true;
            if (!have) { std::fputs("FAIL R7 missing from the results (build with -DN60_BENCH_ANC)\n", stderr); ++errors; }
        }
    }
    writeJson(cfg.out, res, cfg);
    Gate total;
    if (!cfg.baseline.empty()) {
        if (haveBase) {
            const Gate g = compareBaseline(res, baseIn);
            total.fails += g.fails;
            total.warns += g.warns;
        } else {
            std::printf("note: no baseline at %s; regression gate skipped (commit one from the nightly artifact)\n", cfg.baseline.c_str());
        }
    }
    if (!cfg.budgets.empty()) {
        Results bud;
        if (readFlat(cfg.budgets, bud)) {
            const Gate g = compareBudgets(res, bud, cfg.enforceBudgets);
            total.fails += g.fails;
            total.warns += g.warns;
        } else {
            std::fprintf(stderr, "cannot read budgets %s\n", cfg.budgets.c_str());
            ++errors;
        }
    }
    std::printf("bench: %d error(s), %d gate failure(s), %d warning(s)\n", errors, total.fails, total.warns);
    return errors == 0 && total.fails == 0 ? 0 : 1;
}
