// E23 S5e: the graph rests once the audible tail is over, while the control state that settles in silence (detectors, gain
// smoothers, measurements, releases) keeps running until it has, so a resume matches a graph that never idles. Each case is
// a twin pair: the same programme into an idle-enabled graph and a never-idle one, with rests that end just after entry,
// part-way through settling and after it (then two further hours on the idle graph alone, once the twin's state is at rest).
// E23 S5f: LOUDNESS and PROTECTION settle by moving only their control state; cases wake them around the points where that
// state changes regime, and count the stages still rendered in full while idle. `quiet` checks that quiet programme never
// rests and that a very quiet fade-in out of a rest wakes in its first block.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

#include "graph_debug.hpp"
#include "n60/graph.h"

namespace {

std::atomic<int> failures{0};
void check(bool ok, const char *name, const char *what, double rate, double a = 0, double b = 0) {
    if (!ok) { std::fprintf(stderr, "FAIL %s: %s at %.0f (%g, %g)\n", name, what, rate, a, b); ++failures; }
}

constexpr double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
constexpr uint32_t kBlock = 512;
constexpr float kResume = 4.0f * 5.9604645e-8f;  // test_idle's resume bound

struct Stage {
    uint32_t kind;
    std::vector<float> params;
    uint32_t laneA = N60_LANE_ALL, laneB = 0;
    uint64_t mask = 0;
};

struct Case {
    const char *name;
    uint32_t lanes;
    std::vector<Stage> stages;           // stage ids are the index + 1
    n60_param_record change{0, 0, 0, 0};  // posted to both graphs part-way through the middle rest (stageId 0: none)
    bool hours = false;                  // the last rest goes on for two more hours
    std::vector<double> points;          // S5f: further rests, each woken after that many seconds of silence
    bool rebuild = false;                // S5f: republish the graph part-way through the settled rest
    bool cheap = false;                  // S5f: every settling stage has a control step (LOUDNESS, PROTECTION)
    n60_param_record flip{0, 0, 0, 0};   // S5f: a live mode switch posted while the programme plays, before any rest
    bool exact = false;                  // S5f: only control-step stages, so until full settle the twins are the same
};

// ---- the cases -------------------------------------------------------------------------------------------------

// LOUDNESS as the app starts it: match on, target -16 LUFS, 12 dB, attack 1 s, release 3 s.
std::vector<float> loudness(bool match, bool gate, bool contour, bool leveler, float release = 3) {
    return {match ? 1.0f : 0.0f, gate ? 1.0f : 0.0f, -16, 12, 1, release, contour ? 1.0f : 0.0f, 1, contour ? 1.0f : 0.0f,
            contour ? 1.0f : 0.0f, 80, 10, 3, 0.5f, leveler ? 1.0f : 0.0f, leveler ? 1.0f : 0.0f, 200, 4000, 10, 2, 6, 100, 100,
            500, -50, 1, 6, 10, 800, 0.2f, 0.8f, 0.5f};
}

std::vector<float> multibandTree() {
    std::vector<float> p = {1, 120, 3000, 0, 0, -40, -40, -40, 4, 4, 4, 5, 5, 5, 300, 300, 300, 6, 6, 6, 80, 0, 0, 1.5f, 0, -1.5f, 1, 0, 1};
    const float tail[] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 100, 128, 1};  // RMS on band 0, 128 frames look-ahead, band-pass tree
    p.insert(p.end(), tail, tail + 15);
    return p;
}

Case representative() {
    Case c{"representative", 3, {}, {0, 0, 0, 0}, true};
    std::vector<float> cleanup(26, 0.0f);  // DC blocker and infrasonic filter
    cleanup[0] = 1; cleanup[1] = 1; cleanup[2] = 20; cleanup[3] = 1; cleanup[5] = 50; cleanup[6] = 3; cleanup[7] = 20; cleanup[9] = 50;
    for (int i = 10; i < 26; ++i) cleanup[i] = -30;
    c.stages.push_back({N60_STAGE_SANITISE, {}});
    c.stages.push_back({N60_STAGE_CLEANUP, cleanup, 0, 1});
    c.stages.push_back({N60_STAGE_PEQ, {0, 40, 4, 1, 0, 100, -3, 2, 0, 250, -3, 1.2f, 0, 800, 2, 1.5f, 0, 2000, -2, 3, 0, 6000, -6, 0.7f, 2, 10000, 2, 0.7f}});
    c.stages.push_back({N60_STAGE_LOUDNESS, loudness(true, false, false, false), 0, 1});
    c.stages.push_back({N60_STAGE_STEREO_CROSSOVER, {80, 0, 0, 1, 0, 0, 80, 0.7f, N60_GRAPH_FILTER_LINKWITZ_RILEY, 4, N60_GRAPH_FILTER_LINKWITZ_RILEY, 4}, 0, 1});
    c.stages.push_back({N60_STAGE_PROTECTION, {1, -1, 1, 50, 5, 1, 2, 4}});  // word 4: auto release
    c.stages.push_back({N60_STAGE_FINAL_METER, {}});
    c.cheap = true;
    return c;
}

std::vector<Case> cases() {
    const uint64_t both = 3;
    std::vector<Case> v;
    v.push_back(representative());
    Case changed = representative();
    changed.name = "representative, a publish during the rest";
    changed.change = {3, 2, 3.0f, 0};  // PEQ stage (id 3): first section's gain
    changed.hours = false;
    v.push_back(changed);
    v.push_back({"loudness match gated, contour, leveler", 3, {{N60_STAGE_LOUDNESS, loudness(true, true, true, true, 1), 0, 1}}});
    v.push_back({"protection auto release", 2, {{N60_STAGE_PROTECTION, {1, -12, 1, 50, 5, 1, 2, 4}}}});
    v.push_back({"protection gain rider", 2, {{N60_STAGE_PROTECTION, {1, -12, 1, 100, 5, 1, 2, 0, 0, 0, 0, 0, 0, 0, 1, 3, 6, 0, 4}}}});
    v.push_back({"compressor long release, rms, lookahead", 2, {{N60_STAGE_COMPRESSOR, {-40, 8, 6, 5, 800, 6, 0, 1, 300, 1, 0, 0, 1, 100, 256}, N60_LANE_ALL, 0, both}}});
    v.push_back({"expander hold, lookahead", 2, {{N60_STAGE_EXPANDER, {-20, 2, -20, 5, 500, 1, 200, 0, 1, 200, 300, 0, 0, 256}, N60_LANE_ALL, 0, both}}});
    v.push_back({"compressor side-chain listen", 2, {{N60_STAGE_COMPRESSOR, {-40, 8, 6, 5, 800, 6, 0, 0, 40, 1, 0, 0, 0, 100, 0, 1}, N60_LANE_ALL, 0, both}}});
    v.push_back({"two lookaheads in series", 2, {{N60_STAGE_COMPRESSOR, {-40, 8, 6, 5, 300, 6, 0, 0, 0, 1, 0, 0, 0, 100, 8192}, N60_LANE_ALL, 0, both},
                                                 {N60_STAGE_EXPANDER, {-20, 2, -20, 5, 300, 1, 0, 0, 0, 10, 0, 100, 0, 8192}, N60_LANE_ALL, 0, both}}});
    v.push_back({"dyn eq upward", 2, {{N60_STAGE_DYN_EQ, {1, 0, 100, 1, 6, -40, 3, -12, 100, 1000, 2, -40, 3, 6, 0, 200}, N60_LANE_ALL, 0, both}}});
    v.push_back({"multiband rms, lookahead", 2, {{N60_STAGE_MULTIBAND, multibandTree(), 0, 1}}});
    v.push_back({"deess", 2, {{N60_STAGE_DEESS, {1, 1500, -3, 1, 2000, -40, 4, -12, 0.5f, 1, 1000, 0}, 0, 1}}});
    v.push_back({"ambient", 2, {{N60_STAGE_AMBIENT, {3, 100, 0, 1, 1000, 1, 1, 8000, 0, 1}}}});
    for (size_t i = 2; i <= 4; ++i) v[i].cheap = v[i].exact = true;
    // E23 S5f. In silence the measurement falls 1.45 dB a second: the match gain leaves its clamp after some seconds and the
    // gate (-60 LUFS) closes after some tens of seconds, at a time that depends on the level before the rest.
    const std::vector<double> crossings = {6, 9, 12, 16, 22, 30, 34, 38, 42, 60};
    const auto crossing = [&](const char *name, std::vector<float> params) {  // exact twins
        Case c{name, 2, {{N60_STAGE_LOUDNESS, std::move(params), 0, 1}}};
        c.points = crossings;
        c.cheap = c.exact = true;
        v.push_back(c);
    };
    crossing("loudness match only, gate on", loudness(true, true, false, false));
    std::vector<float> wide = loudness(true, false, false, false);
    wide[3] = 20;  // the widest correction: the gain stays off its clamp for longer
    crossing("loudness match only, gate off", wide);
    Case swapped{"rider and loudness, a rebuild during the rest", 2, {{N60_STAGE_LOUDNESS, loudness(true, true, true, true, 1), 0, 1},
                                                                     {N60_STAGE_PROTECTION, {1, -12, 1, 100, 5, 1, 2, 0, 0, 0, 0, 0, 0, 0, 1, 3, 6, 0, 4}}}};
    swapped.rebuild = true;
    swapped.cheap = swapped.exact = true;
    v.push_back(swapped);
    Case clipper{"protection rider, auto release, clipper", 2, {{N60_STAGE_PROTECTION, {1, -12, 1, 100, 5, 1, 2, 1, 3, -6, 0.5f, 0, 1, 0, 1, 3, 6, 0, 4}}}};
    clipper.points = {1, 3, 8, 20, 45, 90};
    clipper.cheap = clipper.exact = true;
    v.push_back(clipper);
    std::vector<float> centre = loudness(true, false, true, true, 3);
    centre[8] = 0;   // contour by volume, not per band
    centre.push_back(3);  // [32]: the centre lane is channel 3
    Case surround{"loudness centre leveler, simple contour", 6, {{N60_STAGE_LOUDNESS, centre, 0, 1}}};
    surround.points = {2, 5, 10, 34};
    surround.cheap = surround.exact = true;
    v.push_back(surround);
    // Per-band contour from a calibrated level, switched to by-volume contour while playing: the band filters stay as they
    // were, and must not keep the stage in full renders.
    std::vector<float> calibrated = loudness(true, true, true, false);
    calibrated[9] = 2;  // level source: calibrated
    calibrated.push_back(0);   // no centre lane
    calibrated.push_back(75);  // seat level
    Case switched{"loudness contour switched while playing", 2, {{N60_STAGE_LOUDNESS, calibrated, 0, 1}}};
    switched.flip = {1, 8, 0.0f, 0};  // per band off
    switched.points = {9, 34};
    switched.cheap = switched.exact = true;
    v.push_back(switched);
    return v;
}

// ---- the twin pair ---------------------------------------------------------------------------------------------

uint64_t mix(uint64_t x) {
    x += 0x9E3779B97F4A7C15ull;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ull;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBull;
    return x ^ (x >> 31);
}
float noise(uint64_t pos, uint64_t seed) {  // +-1
    return static_cast<float>(static_cast<int64_t>(mix(pos * 64 + seed * 0x1000193ull)) >> 40) / 8388608.0f;
}

struct Rig {
    n60_graph *g = nullptr;
    uint32_t lanes = 0;
    std::vector<std::vector<float>> in, out;
    bool build(const Case &c, double rate, bool policy) {
        if (!describe(c, rate, [&](const n60_graph_desc &desc) { return n60_graph_build(&desc, &g); })) return false;
        in.assign(lanes, std::vector<float>(kBlock));
        out.assign(lanes, std::vector<float>(kBlock));
        n60_graph_set_idle_policy(g, policy ? 1 : 0);
        return true;
    }
    template <typename F> bool describe(const Case &c, double rate, F &&use) {
        std::vector<n60_stage_desc> stages;
        for (size_t i = 0; i < c.stages.size(); ++i) {
            const Stage &s = c.stages[i];
            n60_stage_desc d;
            std::memset(&d, 0, sizeof d);
            d.structSize = sizeof d;
            d.kind = s.kind;
            d.stageId = static_cast<uint32_t>(i + 1);
            d.laneA = s.mask != 0 ? 0 : s.laneA;
            d.laneB = s.laneB;
            d.laneMask = s.mask;
            d.paramCount = static_cast<uint32_t>(s.params.size());
            d.params = s.params.empty() ? nullptr : s.params.data();
            stages.push_back(d);
        }
        n60_graph_desc desc;
        std::memset(&desc, 0, sizeof desc);
        desc.structSize = sizeof desc;
        desc.abiVersion = N60_GRAPH_ABI_VERSION;
        desc.sampleRate = rate;
        desc.maxBlockFrames = kBlock;
        desc.inputChannels = desc.outputChannels = lanes = c.lanes;
        desc.firScheme = N60_FIR_SCHEME_NONUNIFORM;
        desc.stages = stages.data();
        desc.stageCount = static_cast<uint32_t>(stages.size());
        return use(desc) == N60_STATUS_OK;
    }
    ~Rig() { if (g != nullptr) n60_graph_retire(g); }
    n60_idle_status step(float gain, uint64_t pos) {
        for (uint32_t c = 0; c < lanes; ++c) {
            for (uint32_t i = 0; i < kBlock; ++i) in[c][i] = gain != 0.0f ? gain * noise(pos + i, c + 1) : 0.0f;
        }
        return process();
    }
    n60_idle_status process() {  // the block now in `in`
        const float *ip[N60_GRAPH_MAX_CHANNELS];
        float *op[N60_GRAPH_MAX_CHANNELS];
        for (uint32_t c = 0; c < lanes; ++c) {
            ip[c] = in[c].data();
            op[c] = out[c].data();
        }
        n60_graph_process(g, ip, op, kBlock);
        n60_idle_status st{};
        st.structSize = sizeof st;
        n60_graph_get_idle_status(g, &st);
        return st;
    }
};

// The largest difference between the two graphs' readouts of every stage that has one, in the units each reports.
float readoutDiff(const Case &c, n60_graph *a, n60_graph *b) {
    float worst = 0;
    const auto d = [&](float x, float y) { worst = std::max(worst, std::fabs(x - y)); };
    for (size_t i = 0; i < c.stages.size(); ++i) {
        const uint32_t id = static_cast<uint32_t>(i + 1);
        switch (c.stages[i].kind) {
            case N60_STAGE_LOUDNESS: {
                n60_loudness_readback x{}, y{};
                x.structSize = y.structSize = sizeof x;
                if (n60_graph_read_loudness(a, id, &x) != N60_STATUS_OK || n60_graph_read_loudness(b, id, &y) != N60_STATUS_OK) return 1e9f;
                d(x.shortTermLufs, y.shortTermLufs);
                d(x.matchGainDb, y.matchGainDb);
                d(x.contourScale, y.contourScale);
                d(x.lowCompensationDb, y.lowCompensationDb);
                d(x.highCompensationDb, y.highCompensationDb);
                d(x.estimatedPhons, y.estimatedPhons);
                d(x.dialogueProgramDbfs, y.dialogueProgramDbfs);
                d(x.dialogueBandDbfs, y.dialogueBandDbfs);
                d(x.dialogueGapDb, y.dialogueGapDb);
                d(x.dialogueVoiceConfidence, y.dialogueVoiceConfidence);
                d(x.dialogueBoostDb, y.dialogueBoostDb);
                break;
            }
            case N60_STAGE_COMPRESSOR:
            case N60_STAGE_EXPANDER:
            case N60_STAGE_PROTECTION: {
                n60_dynamics_readback x{}, y{};
                x.structSize = y.structSize = sizeof x;
                if (n60_graph_read_dynamics(a, id, 0, &x) != N60_STATUS_OK || n60_graph_read_dynamics(b, id, 0, &y) != N60_STATUS_OK) return 1e9f;
                d(x.grNowDb, y.grNowDb);
                d(x.effectiveReleaseMs, y.effectiveReleaseMs);
                d(x.riderNowDb, y.riderNowDb);
                d(x.sustainedNowDb, y.sustainedNowDb);
                d(x.sustainedPreRiderDb, y.sustainedPreRiderDb);
                // Peaks since the last read, which only protection moves while idle: a held stage has no new ones.
                if (c.stages[i].kind == N60_STAGE_PROTECTION) {
                    d(x.grMaxDb, y.grMaxDb);
                    d(x.riderMaxDb, y.riderMaxDb);
                }
                break;
            }
            default: break;
        }
    }
    return worst;
}

struct Result {
    double restSeconds = 0, settleSeconds = 0;
    float worst = 0, worstReadout = 0;
};

Result run(const Case &c, double rate) {
    Result res;
    Rig a, b;
    check(a.build(c, rate, true) && b.build(c, rate, false), c.name, "build", rate);
    if (a.g == nullptr || b.g == nullptr) return res;
    const auto blocks = [&](double seconds) { return static_cast<uint64_t>(seconds * rate / kBlock) + 1; };
    uint64_t pos = 0, count = 0;
    n60_idle_status st{};
    const auto both = [&](float gain) {
        const n60_idle_status sa = a.step(gain, pos);
        b.step(gain, pos);
        pos += kBlock;
        for (uint32_t l = 0; l < a.lanes; ++l)
            for (uint32_t i = 0; i < kBlock; ++i) {
                const float diff = std::fabs(a.out[l][i] - b.out[l][i]);
                res.worst = std::isfinite(diff) ? std::max(res.worst, diff) : 1e9f;
            }
        if (++count % 16 == 0) res.worstReadout = std::max(res.worstReadout, readoutDiff(c, a.g, b.g));
        st = sa;
    };
    for (uint64_t k = blocks(2.0); k > 0; --k) both(0.9f);
    if (c.flip.stageId != 0) {
        check(n60_graph_post_params(a.g, &c.flip, 1) == N60_STATUS_OK && n60_graph_post_params(b.g, &c.flip, 1) == N60_STATUS_OK,
              c.name, "switch while playing", rate);
        for (uint64_t k = blocks(1.0); k > 0; --k) both(0.9f);
    }
    const double hold = st.holdFrames / rate;
    const double settle = std::max(n60_graph_debug_idle_settle_frames(a.g) / rate, hold);
    res.settleSeconds = settle;

    // A rest of `seconds`, then `resume` seconds of programme. Returns nothing; checks that the graph rested.
    const auto rest = [&](const char *which, double seconds, float resumeGain, double resume, bool publish) {
        bool rested = false;
        const uint64_t n = blocks(seconds);
        for (uint64_t k = 0; k < n; ++k) {
            if (publish && k == n / 2 && c.change.stageId != 0) {
                check(rested, c.name, "resting when the publish arrives", rate);
                check(n60_graph_post_params(a.g, &c.change, 1) == N60_STATUS_OK && n60_graph_post_params(b.g, &c.change, 1) == N60_STATUS_OK,
                      c.name, "publish", rate);
                both(0.0f);
                check(st.idle == 0, c.name, "a publish wakes the graph", rate);
                rested = false;
                continue;
            }
            both(0.0f);
            if (st.idle != 0 && !rested) {
                rested = true;
                if (res.restSeconds == 0) res.restSeconds = (k + 1) * kBlock / rate;
            }
        }
        check(rested && st.idle != 0, c.name, which, rate, seconds, hold);
        for (uint64_t k = blocks(resume); k > 0; --k) both(resumeGain);
    };
    rest("rested, resumed just after entry", hold + 0.2, 0.9f, 1.0, false);
    rest("rested, resumed part-way through settling", std::max(settle * 0.5, hold + 0.2), 0.01f, 1.0, true);
    for (double seconds : c.points) {
        if (seconds > hold + 0.2) rest("rested, resumed around a regime crossing", seconds, 0.9f, 1.0, false);
    }
    // Nothing has been held yet, so the control steps have left exactly the state a render would have.
    if (c.exact) {
        check(res.worst == 0.0f && res.worstReadout <= 1e-9f, c.name, "identical to the never-idle twin before full settle", rate,
              res.worst, res.worstReadout);
    }
    // The settled rest. Once the filters and rings have drained, a stage with a control step is not rendered again.
    const uint64_t n = blocks(settle + 5.0), drained = blocks(std::max(hold + 4.0, 6.0));
    uint64_t renders = 0;
    for (uint64_t k = 0; k < n; ++k) {
        if (c.rebuild && k == n / 2) {
            Case other = c;
            other.stages[0].params[2] = -20;  // another loudness target: the measurement and gains carry over
            const auto publish = [&](Rig &r) {
                return r.describe(other, rate, [&](const n60_graph_desc &d) { return n60_graph_publish(r.g, &d); });
            };
            check(publish(a) && publish(b), c.name, "rebuild", rate);
        }
        both(0.0f);
        if (k == drained) renders = n60_graph_debug_idle_full_renders(a.g);
    }
    check(st.idle != 0, c.name, "resting after settling", rate);
    if (c.cheap && !c.rebuild && n > drained) {
        check(n60_graph_debug_idle_full_renders(a.g) == renders, c.name, "settling costs no full render once the filters have drained",
              rate, static_cast<double>(n60_graph_debug_idle_full_renders(a.g) - renders), static_cast<double>(n - drained));
    }
    if (c.hours) {  // two hours more on the idle graph alone: the twin's control state is at rest, so it need not render them
        bool zeros = true;
        for (uint64_t k = blocks(7200.0); k > 0; --k) {
            st = a.step(0.0f, 0);
            for (uint32_t l = 0; l < a.lanes; ++l) zeros = zeros && a.out[l][0] == 0.0f;
        }
        check(st.idle != 0 && zeros, c.name, "still resting, in exact zeros, hours later", rate);
    }
    for (uint64_t k = blocks(3.0); k > 0; --k) both(0.9f);
    res.worstReadout = std::max(res.worstReadout, readoutDiff(c, a.g, b.g));
    check(res.worst <= kResume, c.name, "output matches the never-idle twin within the resume bound", rate, res.worst, kResume);
    check(res.worstReadout <= 0.01f, c.name, "readouts match the never-idle twin", rate, res.worstReadout);
    return res;
}

// Quiet programme is not silence. A programme of about one 24-bit step, and one tiny sample a block on one channel, never
// rest; a very quiet fade-in out of a rest, mid-settle or settled, wakes in the block of its first non-zero sample.
void quiet(const Case &c, double rate) {
    const float kLsb = 1.2e-7f;
    Rig a, b;
    check(a.build(c, rate, true) && b.build(c, rate, false), c.name, "build", rate);
    if (a.g == nullptr || b.g == nullptr) return;
    const auto blocks = [&](double seconds) { return static_cast<uint64_t>(seconds * rate / kBlock) + 1; };
    float worst = 0, readout = 0;
    uint64_t pos = 0;
    // `fill` writes a's input (lanes of zeros to start with); b gets the same.
    const auto both = [&](auto &&fill) {
        for (auto &lane : a.in) std::fill(lane.begin(), lane.end(), 0.0f);
        fill(a.in);
        b.in = a.in;
        const n60_idle_status st = a.process();
        b.process();
        pos += kBlock;
        for (uint32_t l = 0; l < a.lanes; ++l)
            for (uint32_t i = 0; i < kBlock; ++i) worst = std::max(worst, std::fabs(a.out[l][i] - b.out[l][i]));
        return st;
    };
    const auto programme = [&](float gain) {
        return [&, gain](auto &in) {
            for (uint32_t l = 0; l < a.lanes; ++l)
                for (uint32_t i = 0; i < kBlock; ++i) in[l][i] = gain * noise(pos + i, l + 1);
        };
    };
    const auto silence = [](auto &) {};
    for (uint64_t k = blocks(2.0); k > 0; --k) both(programme(0.9f));
    const double hold = a.step(0.9f, pos).holdFrames / rate;
    b.step(0.9f, pos);
    pos += kBlock;
    const double settle = std::max(n60_graph_debug_idle_settle_frames(a.g) / rate, hold);

    bool rested = false;
    for (uint64_t k = blocks(hold + 5.0); k > 0; --k) rested = both(programme(kLsb)).idle != 0 || rested;
    check(!rested, c.name, "programme at one 24-bit step never rests", rate);
    for (uint64_t k = blocks(hold + 5.0); k > 0; --k) {
        const uint32_t at = static_cast<uint32_t>(k % kBlock), lane = static_cast<uint32_t>(k / kBlock % a.lanes);
        rested = both([&](auto &in) { in[lane][at] = kLsb; }).idle != 0 || rested;
    }
    check(!rested, c.name, "one tiny sample a block on one channel never rests", rate);
    check(n60_graph_debug_idle_full_renders(a.g) == 0, c.name, "quiet programme never takes the idle path", rate);
    check(worst == 0.0f, c.name, "quiet programme renders exactly as without idling", rate, worst);

    const double mid[] = {hold + 0.5, 12.0, 34.0, settle * 0.5, settle + 5.0};
    for (double seconds : mid) {
        if (seconds <= hold + 0.2) continue;
        for (uint64_t k = blocks(1.0); k > 0; --k) both(programme(0.9f));
        n60_idle_status st{};
        for (uint64_t k = blocks(seconds); k > 0; --k) st = both(silence);
        check(st.idle != 0, c.name, "resting before the quiet fade-in", rate, seconds);
        // One non-zero sample, the smallest step, at the end of the block: that very block is rendered in full.
        st = both([&](auto &in) { in[a.lanes - 1][kBlock - 1] = kLsb; });
        check(st.idle == 0, c.name, "wakes in the block of the first non-zero sample", rate, seconds);
        readout = std::max(readout, readoutDiff(c, a.g, b.g));
        // Then a fade from one step up to full programme over two seconds: any level step would show here.
        const uint64_t fade = blocks(2.0);
        for (uint64_t k = 0; k < fade; ++k) {
            const float gain = kLsb * std::pow(0.9f / kLsb, static_cast<float>(k) / static_cast<float>(fade));
            check(both(programme(gain)).idle == 0, c.name, "stays awake through the fade-in", rate, seconds);
            if (k % 8 == 0) readout = std::max(readout, readoutDiff(c, a.g, b.g));
        }
        for (uint64_t k = blocks(1.0); k > 0; --k) both(programme(0.9f));
        readout = std::max(readout, readoutDiff(c, a.g, b.g));
    }
    check(worst <= kResume, c.name, "output matches the never-idle twin after a quiet fade-in", rate, worst, kResume);
    check(readout <= 0.01f, c.name, "gains match the never-idle twin at and after the wake", rate, readout);
    std::printf("  quiet %-44s %.0f: worst diff %g, readouts %g\n", c.name, rate, worst, readout);
}

// Waking costs no more than any other rendered block: nothing is caught up. The best of several wakes against the slowest
// ordinary blocks, so that a scheduling hiccup does not fail it.
void wakeCost(double rate) {
    const Case c = representative();
    Rig a;
    check(a.build(c, rate, true), c.name, "build", rate);
    if (a.g == nullptr) return;
    const auto timed = [&](float gain, uint64_t pos) {
        const auto t0 = std::chrono::steady_clock::now();
        a.step(gain, pos);
        return std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
    };
    uint64_t pos = 0;
    std::vector<double> ordinary, wakes;
    for (int k = 0; k < 200; ++k) ordinary.push_back(timed(0.9f, pos += kBlock));
    const uint64_t bytes = n60_graph_debug_peak_rt_bytes(a.g);
    for (double seconds : {20.0, 60.0, 200.0, 400.0, 3600.0}) {
        for (uint64_t k = static_cast<uint64_t>(seconds * rate / kBlock); k > 0; --k) a.step(0.0f, 0);
        wakes.push_back(timed(0.9f, pos += kBlock));
        for (int k = 0; k < 40; ++k) ordinary.push_back(timed(0.9f, pos += kBlock));
    }
    std::sort(ordinary.begin(), ordinary.end());
    std::sort(wakes.begin(), wakes.end());
    const double median = ordinary[ordinary.size() / 2], wake = wakes[wakes.size() / 2];
    check(wake <= 10.0 * median + 500e-6, c.name, "a waking block costs about what any block does", rate, wake * 1e6, median * 1e6);
    check(n60_graph_debug_peak_rt_bytes(a.g) == bytes, c.name, "waking adds no bulk work", rate,
          static_cast<double>(n60_graph_debug_peak_rt_bytes(a.g)), static_cast<double>(bytes));
    std::printf("  wake %.0f: median wake %.1f us, median ordinary block %.1f us\n", rate, wake * 1e6, median * 1e6);
}

}  // namespace

// No arguments: every case at every rate, then the wake cost. ctest splits the same work into entries (core/CMakeLists.txt):
//   cases <first> <last> <firstRate> <lastRate>   those cases (last -1: to the end) at those indices of kRates
//   wake                                          the wake cost alone
//   quiet [0|1]                                   quiet programme and quiet fade-ins (44.1, 96, 384 kHz), one graph or both
int main(int argc, char **argv) {
    const std::vector<Case> all = cases();
    long first = 0, last = -1, rateFirst = 0, rateLast = static_cast<long>(std::size(kRates)) - 1;
    bool wake = true;
    const bool wakeOnly = argc == 2 && std::strcmp(argv[1], "wake") == 0;
    const bool quietOnly = (argc == 2 || argc == 3) && std::strcmp(argv[1], "quiet") == 0;
    const long quietGraph = argc == 3 ? std::strtol(argv[2], nullptr, 10) : -1;  // -1: both
    if (argc == 6 && std::strcmp(argv[1], "cases") == 0) {
        first = std::strtol(argv[2], nullptr, 10);
        last = std::strtol(argv[3], nullptr, 10);
        rateFirst = std::strtol(argv[4], nullptr, 10);
        rateLast = std::strtol(argv[5], nullptr, 10);
        wake = false;
    } else if (argc != 1 && !wakeOnly && !quietOnly) {
        std::fprintf(stderr, "usage: test_idle_rest [wake | quiet [0|1] | cases <first> <last> <firstRate> <lastRate>]\n");
        return 2;
    }
    if (last < 0) last = static_cast<long>(all.size()) - 1;
    if (first < 0 || first > last || last >= static_cast<long>(all.size()) || rateFirst < 0 || rateFirst > rateLast ||
        rateLast >= static_cast<long>(std::size(kRates))) {
        std::fprintf(stderr, "no such case or rate\n");
        return 2;
    }
    if (wakeOnly || quietOnly) first = last + 1;
    if (quietOnly) wake = false;
    if (quietOnly || argc == 1) {
        std::vector<std::thread> threads;
        for (double rate : {44100.0, 96000.0, 384000.0})
            threads.emplace_back([&all, rate, quietGraph] {
                if (quietGraph != 1) quiet(all[0], rate);               // the representative graph
                if (quietGraph != 0) quiet(all[all.size() - 4], rate);  // gain rider and every loudness part
            });
        for (std::thread &t : threads) t.join();
    }
    for (long n = first; n <= last; ++n) {
        const Case &c = all[static_cast<size_t>(n)];
        std::vector<Result> results(static_cast<size_t>(rateLast - rateFirst + 1));
        std::vector<std::thread> threads;
        for (size_t i = 0; i < results.size(); ++i)
            threads.emplace_back([&, i] { results[i] = run(c, kRates[static_cast<size_t>(rateFirst) + i]); });
        for (std::thread &t : threads) t.join();
        float worst = 0, readout = 0;
        double restLo = 1e9, restHi = 0, settle = 0;
        for (const Result &r : results) {
            worst = std::max(worst, r.worst);
            readout = std::max(readout, r.worstReadout);
            restLo = std::min(restLo, r.restSeconds);
            restHi = std::max(restHi, r.restSeconds);
            settle = std::max(settle, r.settleSeconds);
        }
        std::printf("  %-44s rest %.2f-%.2f s, settle %.1f s, worst diff %g, readouts %g\n", c.name, restLo, restHi, settle, worst, readout);
        std::fflush(stdout);
        if (std::strncmp(c.name, "representative", 14) == 0) {
            check(restHi < 30.0, c.name, "rests within 30 s", 0, restHi);
            check(settle > 200.0, c.name, "the control state still has minutes to settle", 0, settle);
        }
    }
    if (wake) {
        wakeCost(48000);
        wakeCost(384000);
    }
    if (failures.load() != 0) { std::printf("%d failure(s)\n", failures.load()); return 1; }
    std::puts("n60core idle rest: ok");
    return 0;
}
