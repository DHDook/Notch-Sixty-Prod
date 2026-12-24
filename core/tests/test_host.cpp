// E21 S11: n60_host_process. Checks, at the eight standard rates: (1) the host's chunked, gained output equals a
// reference that drives n60_graph_process directly with the stereo bridge's old gain and meter arithmetic, bit for
// bit, for block sizes below, at and above the graph's maximum block; (2) the hooks see every chunk with the right
// offsets and sample time; (3) a malformed block writes nothing; (4) the ramp, fade and deadline helpers; (5) the
// realtime call never allocates (counted global operator new).
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <vector>

#include "n60/graph.h"
#include "n60/host.h"

static std::atomic<bool> armed{false};
static std::atomic<long> allocs{0};
void *operator new(std::size_t n) { if (armed.load()) allocs.fetch_add(1); return std::malloc(n ? n : 1); }
void *operator new[](std::size_t n) { if (armed.load()) allocs.fetch_add(1); return std::malloc(n ? n : 1); }
void operator delete(void *p) noexcept { std::free(p); }
void operator delete[](void *p) noexcept { std::free(p); }
void operator delete(void *p, std::size_t) noexcept { std::free(p); }
void operator delete[](void *p, std::size_t) noexcept { std::free(p); }

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0};
static const uint32_t kMaxBlock = 256;

static n60_graph *buildStereo(double rate) {
    n60_layout layout;
    n60_layout_standard(N60_LAYOUT_STEREO, &layout);
    n60_layout_options opt;
    std::memset(&opt, 0, sizeof opt);
    opt.structSize = sizeof opt;
    opt.sampleRate = rate;
    opt.maxBlockFrames = kMaxBlock;
    opt.layout = &layout;
    opt.inputGain = 0.8f;
    opt.protection = 1;
    n60_layout_graph *lg = nullptr;
    n60_graph *g = nullptr;
    if (n60_layout_graph_build(&opt, &lg) != N60_STATUS_OK) return nullptr;
    if (n60_graph_build(n60_layout_graph_desc(lg), &g) != N60_STATUS_OK) g = nullptr;
    n60_layout_graph_free(lg);
    return g;
}

static void signal(std::vector<float> &l, std::vector<float> &r, size_t n) {
    l.resize(n);
    r.resize(n);
    uint32_t s = 99;
    for (size_t i = 0; i < n; ++i) {
        s = s * 1664525u + 1013904223u;
        l[i] = 1.3f * (static_cast<float>(s >> 8) / 8388608.0f - 1.0f);  // peaks above 1 so the meter counts overs
        s = s * 1664525u + 1013904223u;
        r[i] = 0.5f * (static_cast<float>(s >> 8) / 8388608.0f - 1.0f);
    }
}

struct Tap {
    uint32_t chunks = 0, frames = 0, nextStart = 0;
    bool ordered = true, timeOk = true;
    double base = 0.0;
    uint32_t maxSeen = 0;
};

static void onBegin(void *ctx, const n60_host_chunk *c) {
    Tap *t = static_cast<Tap *>(ctx);
    if (c->start != t->nextStart) t->ordered = false;
    if (c->timing.sampleTime != t->base + c->start) t->timeOk = false;
    if (c->frames > t->maxSeen) t->maxSeen = c->frames;
    t->nextStart = c->start + c->frames;
    t->chunks += 1;
    t->frames += c->frames;
}

// The old bridge arithmetic, applied to a graph run directly in chunks of at most kMaxBlock.
static void reference(n60_graph *g, const std::vector<float> &l, const std::vector<float> &r, uint32_t block,
                      n60_host_gain gain, n60_host_ramp ramp, n60_host_fade fade, std::vector<float> &outL,
                      std::vector<float> &outR, float peak[2], double sq[2], uint64_t over[2]) {
    const size_t n = l.size();
    outL.assign(n, 0.0f);
    outR.assign(n, 0.0f);
    peak[0] = peak[1] = 0.0f;
    sq[0] = sq[1] = 0.0;
    over[0] = over[1] = 0;
    float underrun = gain.underrunFade;
    for (size_t pos = 0; pos < n; pos += block) {
        const uint32_t m = static_cast<uint32_t>(n - pos < block ? n - pos : block);
        for (uint32_t start = 0; start < m; start += kMaxBlock) {
            const uint32_t c = m - start < kMaxBlock ? m - start : kMaxBlock;
            std::vector<float> a(l.begin() + pos + start, l.begin() + pos + start + c);
            std::vector<float> b(r.begin() + pos + start, r.begin() + pos + start + c);
            std::vector<float> x(c), y(c);
            const float *in[2] = {a.data(), b.data()};
            float *out[2] = {x.data(), y.data()};
            if (n60_graph_process(g, in, out, c) != N60_STATUS_OK) { std::memset(x.data(), 0, c * 4); std::memset(y.data(), 0, c * 4); }
            for (uint32_t i = 0; i < c; ++i) {
                // exactly the old expression
                float transitionGain;
                if (ramp.remainingFrames == 0 || ramp.totalFrames == 0) transitionGain = ramp.currentGain;
                else {
                    uint32_t completed = ramp.totalFrames - ramp.remainingFrames + 1;
                    float mix = (float)completed / (float)ramp.totalFrames;
                    ramp.currentGain = ramp.startGain + (ramp.targetGain - ramp.startGain) * mix;
                    ramp.remainingFrames -= 1;
                    if (ramp.remainingFrames == 0) ramp.currentGain = ramp.targetGain;
                    transitionGain = ramp.currentGain;
                }
                float startup;
                if (fade.remainingFrames == 0 || fade.totalFrames == 0) startup = gain.master;
                else {
                    uint32_t completed = fade.totalFrames - fade.remainingFrames + 1;
                    float rr = (float)completed / (float)fade.totalFrames;
                    fade.remainingFrames -= 1;
                    startup = gain.master * rr;
                }
                const float g2 = startup * transitionGain * underrun;
                if (gain.underrunFadeOut) { underrun -= gain.underrunFadeStep; if (underrun < 0.0f) underrun = 0.0f; }
                x[i] *= g2;
                y[i] *= g2;
                const float v[2] = {x[i], y[i]};
                for (int k = 0; k < 2; ++k) {
                    const float ab = std::fabs(v[k]);
                    if (ab > peak[k]) peak[k] = ab;
                    sq[k] += (double)v[k] * (double)v[k];
                    if (ab > 1.0f) over[k] += 1;
                }
                outL[pos + start + i] = x[i];
                outR[pos + start + i] = y[i];
            }
        }
    }
}

static void testRate(double rate) {
    std::vector<float> l, r;
    signal(l, r, 1500);
    const uint32_t blocks[] = {1, 37, 128, 256, 300, 1024};
    for (uint32_t block : blocks) {
        n60_graph *gh = buildStereo(rate);
        n60_graph *gr = buildStereo(rate);
        CHECK(gh != nullptr && gr != nullptr, "graph build at %.0f", rate);
        if (gh == nullptr || gr == nullptr) return;
        n60_host host;
        CHECK(n60_host_init(&host, rate, kMaxBlock) == N60_STATUS_OK, "init");
        n60_host_ramp ramp{};
        ramp.currentGain = 1.0f; ramp.startGain = 1.0f; ramp.targetGain = 0.5f; ramp.totalFrames = 700; ramp.remainingFrames = 700;
        n60_host_fade fade{};
        fade.totalFrames = 300; fade.remainingFrames = 300;
        n60_host_gain gain{};
        gain.master = 0.9f; gain.underrunFade = 1.0f;
        gain.underrunFadeOut = 1; gain.underrunFadeStep = 1.0f / 1200.0f;
        std::vector<float> refL, refR;
        float rp[2]; double rs[2]; uint64_t ro[2];
        reference(gr, l, r, block, gain, ramp, fade, refL, refR, rp, rs, ro);
        gain.transition = &ramp;
        gain.startup = &fade;
        n60_host_meter meter{};
        meter.lanes = 2;
        std::vector<float> hl(l.size()), hr(r.size());
        Tap tap;
        for (size_t pos = 0; pos < l.size(); pos += block) {
            const uint32_t m = static_cast<uint32_t>(l.size() - pos < block ? l.size() - pos : block);
            std::vector<float> a(l.begin() + pos, l.begin() + pos + m), b(r.begin() + pos, r.begin() + pos + m);
            std::vector<float> x(m), y(m);
            const float *in[2] = {a.data(), b.data()};
            float *out[2] = {x.data(), y.data()};
            n60_host_block hb;
            std::memset(&hb, 0, sizeof hb);
            hb.structSize = sizeof hb;
            hb.frames = m; hb.lanes = 2; hb.in = in; hb.out = out;
            hb.timing.sampleTime = 1000.0 + (double)pos; hb.timing.flags = N60_HOST_TIME_SAMPLE_VALID;
            hb.outputLanes = 2; hb.gain = &gain; hb.meter = &meter;
            hb.chunkBegin = onBegin; hb.context = &tap;
            tap.nextStart = 0; tap.base = 1000.0 + (double)pos;
            CHECK(n60_host_process(&host, gh, &hb) == N60_STATUS_OK, "process");
            std::memcpy(hl.data() + pos, x.data(), m * 4);
            std::memcpy(hr.data() + pos, y.data(), m * 4);
        }
        CHECK(std::memcmp(hl.data(), refL.data(), hl.size() * 4) == 0 && std::memcmp(hr.data(), refR.data(), hr.size() * 4) == 0,
              "host output differs from the reference at %.0f Hz, block %u", rate, block);
        CHECK(meter.peak[0] == rp[0] && meter.peak[1] == rp[1], "peak differs at %.0f block %u", rate, block);
        CHECK(meter.squareSum[0] == rs[0] && meter.squareSum[1] == rs[1], "square sum differs at %.0f block %u", rate, block);
        CHECK(meter.overRange[0] == ro[0] && meter.overRange[1] == ro[1], "overs differ at %.0f block %u", rate, block);
        CHECK(tap.ordered && tap.timeOk, "chunk order or time at %.0f block %u", rate, block);
        CHECK(tap.maxSeen <= kMaxBlock, "chunk larger than the host maximum");
        n60_host_stats st;
        n60_host_read_stats(&host, &st);
        CHECK(st.frames == l.size() && st.graphFaults == 0, "stats");
        n60_graph_retire(gh);
        n60_graph_retire(gr);
    }
}

static void testMalformed() {
    n60_graph *g = buildStereo(48000.0);
    n60_host host;
    n60_host_init(&host, 48000.0, kMaxBlock);
    std::vector<float> a(64, 0.5f), b(64, 0.5f), x(64, 7.0f), y(64, 7.0f);
    const float *in[2] = {a.data(), b.data()};
    float *out[2] = {x.data(), y.data()};
    n60_host_block hb;
    std::memset(&hb, 0, sizeof hb);
    hb.structSize = sizeof hb;
    hb.frames = 64; hb.lanes = 2; hb.in = in; hb.out = out; hb.outputLanes = 3;  // more than lanes
    CHECK(n60_host_process(&host, g, &hb) == N60_STATUS_BAD_ARGUMENT, "outputLanes > lanes refused");
    hb.outputLanes = 2; hb.lanes = 0;
    CHECK(n60_host_process(&host, g, &hb) == N60_STATUS_BAD_ARGUMENT, "zero lanes refused");
    hb.lanes = 2; hb.structSize = 4;
    CHECK(n60_host_process(&host, g, &hb) == N60_STATUS_BAD_ARGUMENT, "short struct refused");
    const float *inBad[2] = {a.data(), nullptr};
    hb.structSize = sizeof hb; hb.in = inBad;
    CHECK(n60_host_process(&host, g, &hb) == N60_STATUS_BAD_ARGUMENT, "null lane refused");
    CHECK(x[0] == 7.0f && y[63] == 7.0f, "a refused block wrote output");
    CHECK(n60_host_process(nullptr, g, &hb) == N60_STATUS_BAD_ARGUMENT, "null host");
    CHECK(n60_host_init(&host, 0.0, 16) == N60_STATUS_BAD_ARGUMENT && n60_host_init(&host, 48000.0, 0) == N60_STATUS_BAD_ARGUMENT, "init args");
    n60_graph_retire(g);
}

static void testFault() {
    // A block larger than the graph maximum is split by the host, so the way to a graph fault is a host maximum above it.
    n60_graph *g = buildStereo(48000.0);
    n60_host host;
    n60_host_init(&host, 48000.0, kMaxBlock * 2);
    std::vector<float> a(kMaxBlock * 2, 0.5f), b(kMaxBlock * 2, 0.5f), x(kMaxBlock * 2, 7.0f), y(kMaxBlock * 2, 7.0f);
    const float *in[2] = {a.data(), b.data()};
    float *out[2] = {x.data(), y.data()};
    n60_host_block hb;
    std::memset(&hb, 0, sizeof hb);
    hb.structSize = sizeof hb;
    hb.frames = kMaxBlock * 2; hb.lanes = 2; hb.in = in; hb.out = out; hb.outputLanes = 2;
    CHECK(n60_host_process(&host, g, &hb) == N60_STATUS_OK, "a faulted chunk is not an error return");
    n60_host_stats st;
    n60_host_read_stats(&host, &st);
    CHECK(st.graphFaults == 1, "fault counted");
    bool silent = true;
    for (float v : x) silent = silent && v == 0.0f;
    for (float v : y) silent = silent && v == 0.0f;
    CHECK(silent, "faulted chunk is silence");
    n60_graph_retire(g);
}

static void testHelpers() {
    n60_host_ramp r{};
    r.currentGain = 1.0f; r.startGain = 1.0f; r.targetGain = 0.0f; r.totalFrames = 4; r.remainingFrames = 4;
    const float expect[] = {0.75f, 0.5f, 0.25f, 0.0f, 0.0f};
    for (float e : expect) CHECK(n60_host_ramp_next(&r) == e, "ramp step");
    n60_host_fade f{};
    f.totalFrames = 4; f.remainingFrames = 4;
    const float fe[] = {0.25f, 0.5f, 0.75f, 1.0f, 1.0f};
    for (float e : fe) CHECK(n60_host_fade_gain(&f, 1.0f) == e, "fade step");
    n60_host host;
    n60_host_init(&host, 48000.0, 64);
    n60_host_account_deadline(&host, 48, 500000);   // period 1 ms, took 0.5 ms
    n60_host_account_deadline(&host, 48, 1500000);  // overran
    n60_host_stats st;
    n60_host_read_stats(&host, &st);
    CHECK(st.deadlineBlocks == 2 && st.deadlineOverruns == 1, "deadline counts");
    CHECK(std::fabs(st.worstLoad - 1.5f) < 1e-6f, "worst load %f", st.worstLoad);
}

// The output-gain ramp: step size, exact end, retarget from the gain reached, no restart, and the same samples whatever
// the block size, against n60_host_process with a constant master.
static void testGainRamp(double rate) {
    const uint32_t frames = n60_host_gain_ramp_frames(rate);
    CHECK(frames == static_cast<uint32_t>(rate * N60_HOST_GAIN_RAMP_SECONDS + 0.5), "ramp frames at %.0f", rate);
    n60_host_ramp r{};
    n60_host_ramp_set(&r, 0.2f);
    CHECK(n60_host_ramp_next(&r) == 0.2f, "settled");
    n60_host_ramp_follow(&r, 1.0f, frames);
    float prev = 0.2f, step = 0.0f;
    bool rises = true;
    for (uint32_t i = 0; i < frames; ++i) {
        if (i % 64u == 0u) n60_host_ramp_follow(&r, 1.0f, frames);  // the same target every block restarts nothing
        const float g = n60_host_ramp_next(&r);
        rises = rises && g >= prev;
        step = std::fmax(step, g - prev);
        prev = g;
    }
    CHECK(prev == 1.0f && rises, "ends exactly at %.0f", rate);
    CHECK(step <= 0.8f / static_cast<float>(frames) + 2e-7f, "step %.8f at %.0f", step, rate);
    n60_host_ramp_follow(&r, 0.0f, frames);
    for (uint32_t i = 0; i < frames / 3u; ++i) prev = n60_host_ramp_next(&r);
    n60_host_ramp_follow(&r, 0.9f, frames);
    CHECK(std::fabs(n60_host_ramp_next(&r) - prev) <= 1.0f / static_cast<float>(frames) + 2e-7f, "turn at %.0f", rate);
    n60_host_ramp_follow(&r, 0.3f, 0u);
    CHECK(n60_host_ramp_next(&r) == 0.3f, "0 frames jumps");

    std::vector<float> l, rr;
    signal(l, rr, frames + 1000u);
    std::vector<float> whole;
    for (uint32_t block : {64u, 257u, 700u}) {
        n60_graph *g = buildStereo(rate), *plain = buildStereo(rate);
        CHECK(g != nullptr && plain != nullptr, "graphs");
        if (g == nullptr || plain == nullptr) return;
        n60_host host, plainHost;
        n60_host_init(&host, rate, kMaxBlock);
        n60_host_init(&plainHost, rate, kMaxBlock);
        n60_host_ramp ramp{};
        n60_host_ramp_set(&ramp, 1.0f);
        n60_host_ramp_follow(&ramp, 0.25f, frames);
        std::vector<float> x(l.size()), y(l.size()), px(l.size()), py(l.size());
        for (uint32_t at = 0; at < l.size(); at += block) {
            const uint32_t n = std::min<uint32_t>(block, static_cast<uint32_t>(l.size()) - at);
            const float *in[2] = {l.data() + at, rr.data() + at};
            float *out[2] = {x.data() + at, y.data() + at}, *pout[2] = {px.data() + at, py.data() + at};
            n60_host_gain gain{}, unity{};
            gain.master = 9.0f;  // ignored while masterRamp is set
            unity.master = 1.0f;
            gain.underrunFade = unity.underrunFade = 1.0f;
            gain.masterRamp = &ramp;
            n60_host_block hb;
            std::memset(&hb, 0, sizeof hb);
            hb.structSize = sizeof hb;
            hb.frames = n; hb.lanes = 2; hb.in = in; hb.out = out; hb.outputLanes = 2; hb.gain = &gain;
            CHECK(n60_host_process(&host, g, &hb) == N60_STATUS_OK, "ramped block");
            hb.out = pout;
            hb.gain = &unity;
            CHECK(n60_host_process(&plainHost, plain, &hb) == N60_STATUS_OK, "plain block");
        }
        float worst = 0.0f;
        for (size_t i = 0; i < x.size(); ++i) {
            const double law = i + 1 >= frames ? 0.25 : 1.0 - 0.75 * static_cast<double>(i + 1) / frames;
            worst = std::fmax(worst, std::fabs(x[i] - static_cast<float>(px[i] * law)));
        }
        CHECK(worst < 1e-6f, "gain law off by %.8f, block %u at %.0f", worst, block, rate);
        if (whole.empty()) whole = x;
        CHECK(std::memcmp(whole.data(), x.data(), x.size() * sizeof(float)) == 0, "block %u differs at %.0f", block, rate);
        n60_graph_retire(g);
        n60_graph_retire(plain);
    }
}

static void testNoAlloc() {
    n60_graph *g = buildStereo(96000.0);
    n60_host host;
    n60_host_init(&host, 96000.0, kMaxBlock);
    std::vector<float> a(700, 0.1f), b(700, 0.1f), x(700), y(700);
    const float *in[2] = {a.data(), b.data()};
    float *out[2] = {x.data(), y.data()};
    n60_host_ramp ramp{};
    ramp.currentGain = 1.0f; ramp.startGain = 1.0f; ramp.targetGain = 0.5f; ramp.totalFrames = 100; ramp.remainingFrames = 100;
    n60_host_gain gain{};
    n60_host_ramp master{};
    n60_host_ramp_set(&master, 1.0f);
    n60_host_ramp_follow(&master, 0.5f, 2000u);
    gain.master = 1.0f; gain.underrunFade = 1.0f; gain.transition = &ramp; gain.masterRamp = &master;
    n60_host_meter meter{};
    meter.lanes = 2;
    n60_host_block hb;
    std::memset(&hb, 0, sizeof hb);
    hb.structSize = sizeof hb;
    hb.frames = 700; hb.lanes = 2; hb.in = in; hb.out = out; hb.outputLanes = 2; hb.gain = &gain; hb.meter = &meter;
    n60_host_process(&host, g, &hb);  // warm up (the first block adopts the snapshot)
    allocs = 0;
    armed = true;
    for (int i = 0; i < 4; ++i) n60_host_process(&host, g, &hb);
    n60_host_account_deadline(&host, 700, 1000);
    armed = false;
    CHECK(allocs.load() == 0, "n60_host_process allocated %ld times", allocs.load());
    n60_graph_retire(g);
}

// E30 G23: a volume step up on a graph whose contour is taking its bass boost off. The bass must not pass the level it is
// heading for by more than 1 dB, with the boost reserved by a headroom stage and without.
static double riseOvershootDb(double rate, float lowSeat, float maxBoost, bool reserve, uint32_t factor) {
    float loud[34] = {0, 0, -20, 10, 0.5f, 2, 1, 1, 1, 2, 80, maxBoost, 3, 1, 0, 0, 300, 3500, 6, 3, 9, 200, 80, 600,
                      -60, 3, 7, 12, 800, 0.1f, 0.5f, 0.3f, 0, lowSeat};
    const float boost = std::fmin(maxBoost, (80.0f - lowSeat) * 0.25f);
    float trim = reserve ? std::pow(10.0f, -boost / 20.0f) : 1.0f;
    n60_stage_desc stages[2];
    std::memset(stages, 0, sizeof stages);
    for (n60_stage_desc &d : stages) d.structSize = sizeof d;
    stages[0].kind = N60_STAGE_GAIN; stages[0].stageId = 4; stages[0].laneA = N60_LANE_ALL; stages[0].params = &trim; stages[0].paramCount = 1;
    stages[1].kind = N60_STAGE_LOUDNESS; stages[1].stageId = 5; stages[1].laneB = 1; stages[1].params = loud; stages[1].paramCount = 34;
    n60_graph_desc desc;
    std::memset(&desc, 0, sizeof desc);
    desc.structSize = sizeof desc; desc.abiVersion = N60_GRAPH_ABI_VERSION; desc.sampleRate = rate; desc.maxBlockFrames = kMaxBlock;
    desc.inputChannels = desc.outputChannels = 2; desc.stages = stages; desc.stageCount = 2;
    n60_graph *g = nullptr;
    CHECK(n60_graph_build(&desc, &g) == N60_STATUS_OK, "contour graph at %.0f", rate);
    if (g == nullptr) return 99;
    n60_host host;
    n60_host_init(&host, rate, kMaxBlock);
    n60_host_ramp ramp{};
    n60_host_ramp_set(&ramp, std::pow(10.0f, (lowSeat - 80.0f) / 20.0f));
    const size_t half = static_cast<size_t>(rate * 1.5) / kMaxBlock * kMaxBlock, n = 2 * half;
    const uint32_t frames = n60_host_gain_ramp_frames(rate) * factor;
    std::vector<float> x(kMaxBlock), y(kMaxBlock);
    double peak = 0, final = 0;
    for (size_t at = 0; at < n; at += kMaxBlock) {
        if (at == half) {
            const n60_param_record up[2] = {{4, 0, 1.0f, 0}, {5, 33, 80.0f, 0}};
            CHECK(n60_graph_post_params(g, up, 2) == N60_STATUS_OK, "volume up at %.0f", rate);
            n60_host_ramp_follow(&ramp, 1.0f, frames);
        }
        for (uint32_t i = 0; i < kMaxBlock; ++i) x[i] = y[i] = static_cast<float>(0.1 * std::sin(2 * M_PI * 60 * static_cast<double>(at + i) / rate));
        float *lanes[2] = {x.data(), y.data()};
        const float *in[2] = {x.data(), y.data()};
        n60_host_gain gain{};
        gain.underrunFade = 1.0f; gain.masterRamp = &ramp;
        n60_host_block hb;
        std::memset(&hb, 0, sizeof hb);
        hb.structSize = sizeof hb; hb.frames = kMaxBlock; hb.lanes = 2; hb.in = in; hb.out = lanes; hb.outputLanes = 2; hb.gain = &gain;
        CHECK(n60_host_process(&host, g, &hb) == N60_STATUS_OK, "contour block");
        for (float v : x) {
            if (at >= half) peak = std::fmax(peak, std::fabs(v));
            if (at >= n - half / 4) final = std::fmax(final, std::fabs(v));
        }
    }
    n60_graph_retire(g);
    return 20 * std::log10(peak / final);
}

static void testRiseUnderContour(double rate) {
    for (bool reserve : {false, true}) {
        for (float seat : {60.0f, 40.0f, 0.0f}) {
            for (float boost : {12.0f, 20.0f}) {
                const double over = riseOvershootDb(rate, seat, boost, reserve, N60_HOST_GAIN_RISE_FACTOR);
                CHECK(over < 1.0, "bass %.2f dB over at %.0f, from %.0f, boost %.0f, reserve %d", over, rate, seat, boost, reserve);
            }
        }
    }
    const double old = riseOvershootDb(rate, 0.0f, 20.0f, false, 1u);
    CHECK(old > 3.0, "the fall's 50 ms would pass it by %.2f dB at %.0f", old, rate);
}

int main() {
    for (double rate : kRates) testRate(rate);
    for (double rate : kRates) testGainRamp(rate);
    for (double rate : kRates) testRiseUnderContour(rate);
    testMalformed();
    testFault();
    testHelpers();
    testNoAlloc();
    if (failures != 0) { std::fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    std::printf("host: ok\n");
    return 0;
}
