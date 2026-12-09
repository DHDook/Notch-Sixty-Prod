// E14 S2: behavioural tests for the UPMIX stage (graph ABI v60), the correlation-mask stereo upmix with the multichannel
// pass-through. Covers the parameter contract (refusals, live and topology posts, stage order), the reported latency, block-size
// independence (random callbacks of 1..4096 frames bit-identical to a fixed block, through a pass-through cycle), the
// pass-through (engages within one hop of a sample on a non-front lane, is then the delayed input bit for bit, returns after
// 2 s), the strength ramp bound, that the upmix moves a centred source to the centre and diffuse sound to the surrounds,
// the history reset and the readback, at the eight standard rates. E14 S4 adds the fade model (G9), a non-contiguous lane
// mask, a republish while passing through and non-finite input in every pass-through state (G10). Everything is
// deterministic (seeded xorshift).
#include "n60/graph.h"
#include "n60/upmix.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

static int failures = 0;
#define CHECKF(cond, ...)                                                      \
    do {                                                                       \
        if (!(cond)) {                                                         \
            std::fprintf(stderr, "FAIL %s:%d ", __FILE__, __LINE__);           \
            std::fprintf(stderr, __VA_ARGS__);                                 \
            std::fprintf(stderr, "\n");                                        \
            ++failures;                                                        \
        }                                                                      \
    } while (0)

typedef std::vector<float> Buf;
static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const uint32_t kMaxBlock = 4096;
static const uint32_t kId = 9;
static const uint32_t kCh = 6;  // 5.1: FL FR C LFE SL SR on lanes 0..5
static const float kRoles51[kCh] = {N60_ROLE_FRONT_LEFT, N60_ROLE_FRONT_RIGHT, N60_ROLE_FRONT_CENTER,
                                    N60_ROLE_LFE,        N60_ROLE_SIDE_LEFT,   N60_ROLE_SIDE_RIGHT};

static uint32_t rngState = 23;
static float noise() {
    rngState ^= rngState << 13;
    rngState ^= rngState >> 17;
    rngState ^= rngState << 5;
    return static_cast<float>(static_cast<double>(rngState) / 4294967296.0 - 0.5);
}

static Buf params(float strength, float seed, const float *roles, uint32_t count) {
    Buf p = {strength, seed};
    p.insert(p.end(), roles, roles + count);
    return p;
}

struct Graph {
    n60_graph *g = nullptr;
    n60_stage_desc st[2]{};
    n60_graph_desc d{};
    Buf p;
    double rate = 48000;
    uint32_t ch = kCh;

    n60_status make(double r, const Buf &prm, uint64_t mask = 0x3F, uint32_t channels = kCh) {
        rate = r;
        p = prm;
        ch = channels;
        std::memset(st, 0, sizeof st);
        st[0].structSize = sizeof st[0];
        st[0].kind = N60_STAGE_UPMIX;
        st[0].stageId = kId;
        st[0].laneMask = mask;
        st[0].params = p.data();
        st[0].paramCount = static_cast<uint32_t>(p.size());
        std::memset(&d, 0, sizeof d);
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = kMaxBlock;
        d.inputChannels = d.outputChannels = ch;
        d.stages = st;
        d.stageCount = 1;
        return n60_graph_build(&d, &g);
    }
    // Runs lanes `in` (ch buffers of equal length) through the graph in blocks of `block` frames, or random sizes 1..4096.
    void run(const std::vector<Buf> &in, std::vector<Buf> &out, uint32_t block, uint32_t randomSeed = 0) {
        const size_t N = in[0].size();
        out.assign(ch, Buf(N, 0.0f));
        size_t pos = 0;
        uint32_t s = randomSeed;
        std::vector<const float *> ip(ch);
        std::vector<float *> op(ch);
        while (pos < N) {
            uint32_t n = block;
            if (randomSeed != 0) {
                s = s * 1664525u + 1013904223u;
                n = 1 + (s >> 8) % kMaxBlock;
            }
            if (n > N - pos) n = static_cast<uint32_t>(N - pos);
            for (uint32_t c = 0; c < ch; ++c) {
                ip[c] = in[c].data() + pos;
                op[c] = out[c].data() + pos;
            }
            const n60_status st0 = n60_graph_process(g, ip.data(), op.data(), n);
            CHECKF(st0 == N60_STATUS_OK, "process status %d", st0);
            pos += n;
        }
    }
    n60_upmix_readback read() {
        n60_upmix_readback rb;
        std::memset(&rb, 0, sizeof rb);
        rb.structSize = sizeof rb;
        const n60_status s = n60_graph_read_upmix(g, kId, &rb);
        CHECKF(s == N60_STATUS_OK, "read_upmix status %d", s);
        return rb;
    }
    ~Graph() {
        if (g) n60_graph_retire(g);
    }
};

static n60_status post(Graph &G, uint32_t index, float value) {
    n60_param_record r = {kId, index, value, 0};
    return n60_graph_post_params(G.g, &r, 1);
}

// Stereo programme on the front pair (a correlated part plus independent noise), silence elsewhere.
static std::vector<Buf> programme(size_t N, uint32_t ch = kCh) {
    std::vector<Buf> in(ch, Buf(N, 0.0f));
    for (size_t i = 0; i < N; ++i) {
        const float common = 0.3f * noise();
        in[0][i] = common + 0.2f * noise();
        in[1][i] = common + 0.2f * noise();
    }
    return in;
}

// Noise low-passed by four one-pole sections at 6 kHz, so it sits inside the band the upmix steers (to 20 kHz) at every rate.
struct Band {
    double a = 0.0, z[4] = {};
    explicit Band(double rate) : a(1.0 - std::exp(-2.0 * 3.14159265358979323846 * 6000.0 / rate)) {}
    float next() {
        double x = 4.0 * noise();
        for (double &v : z) x = v += a * (x - v);
        return static_cast<float>(x);
    }
};

static void testRefusals() {
    Graph ok;
    CHECKF(ok.make(48000, params(0.5f, 1, kRoles51, kCh)) == N60_STATUS_OK, "5.1 accepted");
    {
        Graph G;
        CHECKF(G.make(48000, params(0.5f, 1, kRoles51, kCh - 1)) == N60_STATUS_BAD_ARGUMENT, "one role short refused");
    }
    {
        Graph G;
        Buf p = params(0.5f, 1, kRoles51, kCh);
        p.push_back(0);
        CHECKF(G.make(48000, p) == N60_STATUS_BAD_ARGUMENT, "one role too many refused");
    }
    {
        Graph G;
        const float r[kCh] = {N60_ROLE_FRONT_LEFT, N60_ROLE_FRONT_CENTER, N60_ROLE_FRONT_CENTER, 0, 0, 0};
        CHECKF(G.make(48000, params(0.5f, 1, r, kCh)) == N60_STATUS_BAD_ARGUMENT, "no front right refused");
    }
    {
        Graph G;
        const float r[kCh] = {N60_ROLE_FRONT_LEFT, N60_ROLE_FRONT_RIGHT, N60_ROLE_SIDE_LEFT, N60_ROLE_SIDE_LEFT, 0, 0};
        CHECKF(G.make(48000, params(0.5f, 1, r, kCh)) == N60_STATUS_BAD_ARGUMENT, "a role twice refused");
    }
    {
        Graph G;
        const float hi = static_cast<float>(N60_ROLE_CUSTOM_1 + 15);
        const float r[kCh] = {N60_ROLE_FRONT_LEFT, N60_ROLE_FRONT_RIGHT, hi, hi, 0, 0};
        CHECKF(G.make(48000, params(0.5f, 1, r, kCh)) == N60_STATUS_BAD_ARGUMENT, "the highest custom role twice refused");
    }
    {
        Graph G;
        CHECKF(G.make(48000, params(1.5f, 1, kRoles51, kCh)) == N60_STATUS_BAD_ARGUMENT, "strength 1.5 refused");
    }
    {
        Graph G;
        CHECKF(G.make(48000, params(0.5f, 1.5f, kRoles51, kCh)) == N60_STATUS_BAD_ARGUMENT, "fractional seed refused");
    }
    {
        Graph G;
        const float r[kCh] = {N60_ROLE_FRONT_LEFT, N60_ROLE_FRONT_RIGHT, 33, 0, 0, 0};
        CHECKF(G.make(48000, params(0.5f, 1, r, kCh)) == N60_STATUS_BAD_ARGUMENT, "role 33 refused");
    }
    {
        Graph G;
        const float r[1] = {N60_ROLE_FRONT_LEFT};
        CHECKF(G.make(48000, params(0.5f, 1, r, 1), 0x1) == N60_STATUS_BAD_ARGUMENT, "a single lane refused");
    }
    {
        // Lanes by laneA / laneB are refused: laneMask only.
        Graph G;
        G.make(48000, params(0.5f, 1, kRoles51, kCh));
        G.st[0].laneA = 1;
        n60_graph *g2 = nullptr;
        CHECKF(n60_graph_build(&G.d, &g2) == N60_STATUS_BAD_ARGUMENT, "laneA refused");
        if (g2) n60_graph_retire(g2);
    }
    // Live posts: strength only.
    CHECKF(post(ok, 0, 0.8f) == N60_STATUS_OK, "strength is live");
    CHECKF(post(ok, 0, 1.2f) == N60_STATUS_BAD_ARGUMENT, "strength out of range refused live");
    CHECKF(post(ok, 1, 3.0f) == N60_STATUS_UNSUPPORTED, "seed needs a new snapshot");
    CHECKF(post(ok, 2, N60_ROLE_FRONT_RIGHT) == N60_STATUS_UNSUPPORTED, "a role needs a new snapshot");
    // Stage order: after METER_IN, before GAIN and the generator.
    {
        const float gain[1] = {1.0f};
        n60_stage_desc s[2];
        std::memset(s, 0, sizeof s);
        s[0] = ok.st[0];
        s[1].structSize = sizeof s[1];
        s[1].kind = N60_STAGE_GAIN;
        s[1].stageId = 3;
        s[1].laneA = N60_LANE_ALL;
        s[1].params = gain;
        s[1].paramCount = 1;
        n60_graph_desc d = ok.d;
        d.stages = s;
        d.stageCount = 2;
        n60_graph *g2 = nullptr;
        CHECKF(n60_graph_build(&d, &g2) == N60_STATUS_OK, "UPMIX then GAIN accepted");
        if (g2) n60_graph_retire(g2);
        g2 = nullptr;
        std::swap(s[0], s[1]);
        CHECKF(n60_graph_build(&d, &g2) == N60_STATUS_BAD_ARGUMENT, "GAIN then UPMIX refused");
        if (g2) n60_graph_retire(g2);
    }
    // Readback refusals.
    {
        n60_upmix_readback rb;
        std::memset(&rb, 0, sizeof rb);
        rb.structSize = sizeof rb - 4;
        CHECKF(n60_graph_read_upmix(ok.g, kId, &rb) == N60_STATUS_ABI_MISMATCH, "short readback refused");
        rb.structSize = sizeof rb;
        CHECKF(n60_graph_read_upmix(ok.g, kId + 1, &rb) == N60_STATUS_BAD_ARGUMENT, "unknown id refused");
        CHECKF(n60_graph_read_upmix(ok.g, kId, nullptr) == N60_STATUS_BAD_ARGUMENT, "null readback refused");
        CHECKF(n60_graph_read_upmix(ok.g, kId, &rb) == N60_STATUS_OK, "readback");
        CHECKF(rb.latencyFrames == n60_upmix_latency_frames(48000) && rb.laneCount == kCh, "readback latency %u lanes %u",
               rb.latencyFrames, rb.laneCount);
        CHECKF(rb.state == N60_UPMIX_STATE_UPMIXING && rb.passEngagements == 0, "fresh stage upmixes");
    }
}

// Latency is one STFT frame at every rate and is part of the graph latency.
static void testLatency() {
    for (double rate : kRates) {
        Graph G;
        CHECKF(G.make(rate, params(0.5f, 1, kRoles51, kCh)) == N60_STATUS_OK, "build at %.0f", rate);
        CHECKF(n60_graph_latency_frames(G.g) == n60_upmix_latency_frames(rate), "rate %.0f graph latency %u vs %u", rate,
               n60_graph_latency_frames(G.g), n60_upmix_latency_frames(rate));
        // About 21 to 23 ms at every standard rate.
        const double ms = 1000.0 * n60_upmix_latency_frames(rate) / rate;
        CHECKF(ms > 20.0 && ms < 24.0, "rate %.0f latency %.2f ms", rate, ms);
    }
}

// Random callbacks of 1..4096 frames give the same output, bit for bit, as fixed blocks, through a pass-through cycle.
static void testBlockSizes() {
    for (double rate : kRates) {
        const size_t N = static_cast<size_t>(rate * 0.6);
        rngState = 101;
        std::vector<Buf> in = programme(N);
        // A centre burst from 0.2 s to 0.25 s: pass-through engages; the stage stays in it for the rest of the run.
        for (size_t i = static_cast<size_t>(rate * 0.2); i < static_cast<size_t>(rate * 0.25); ++i) in[2][i] = 0.1f * noise();
        std::vector<Buf> a, b;
        {
            Graph G;
            G.make(rate, params(0.7f, 3, kRoles51, kCh));
            G.run(in, a, 512);
        }
        {
            Graph G;
            G.make(rate, params(0.7f, 3, kRoles51, kCh));
            G.run(in, b, 0, 977);
        }
        bool same = true;
        for (uint32_t c = 0; c < kCh && same; ++c) same = std::memcmp(a[c].data(), b[c].data(), sizeof(float) * N) == 0;
        CHECKF(same, "rate %.0f random block sizes differ from fixed blocks", rate);
    }
}

// The pass-through engages within one hop of the first sample on a non-front lane, is then the input delayed by the latency
// bit for bit on every lane, and the upmix returns after 2 s with no such sample.
static void testPassThrough() {
    for (double rate : kRates) {
        Graph G;
        G.make(rate, params(1.0f, 5, kRoles51, kCh));
        const uint32_t L = n60_upmix_latency_frames(rate);
        const uint32_t hop = L / 4;
        const uint32_t fade = L;  // G9: the fade lasts one latency
        const uint32_t back = static_cast<uint32_t>(std::lround(N60_UPMIX_RETURN_SECONDS * rate));
        const size_t t0 = static_cast<size_t>(rate * 0.5);       // multichannel source starts
        const size_t t1 = t0 + static_cast<size_t>(rate * 0.3);  // and stops
        const size_t N = t1 + back + static_cast<size_t>(rate * 0.3);
        rngState = 7;
        std::vector<Buf> in = programme(N);
        for (size_t i = t0; i < t1; ++i) {
            in[2][i] = 0.2f * noise();
            in[4][i] = 0.1f * noise();
        }
        // Before t0 the stage upmixes (the surrounds carry ambience); run up to t0 in hop blocks and read the state.
        std::vector<Buf> out(kCh, Buf(N, 0.0f));
        std::vector<const float *> ip(kCh);
        std::vector<float *> op(kCh);
        size_t pos = 0;
        uint32_t engagedAt = 0;
        bool seenToPass = false, seenToUpmix = false;
        while (pos < N) {
            const uint32_t n = static_cast<uint32_t>(std::min<size_t>(hop, N - pos));
            for (uint32_t c = 0; c < kCh; ++c) {
                ip[c] = in[c].data() + pos;
                op[c] = out[c].data() + pos;
            }
            n60_graph_process(G.g, ip.data(), op.data(), n);
            pos += n;
            const n60_upmix_readback rb = G.read();
            if (pos <= t0) CHECKF(rb.state == N60_UPMIX_STATE_UPMIXING, "rate %.0f upmixing before the source", rate);
            if (engagedAt == 0 && rb.state != N60_UPMIX_STATE_UPMIXING) engagedAt = static_cast<uint32_t>(pos);
            seenToPass |= rb.state == N60_UPMIX_STATE_TO_PASS;
            seenToUpmix |= rb.state == N60_UPMIX_STATE_TO_UPMIX;
            if (pos >= t0 + fade + hop && pos < t1 + back) {
                CHECKF(rb.state == N60_UPMIX_STATE_PASSING && rb.passMix == 1.0f, "rate %.0f passing at %zu (state %u)", rate,
                       pos, rb.state);
            }
        }
        CHECKF(engagedAt > t0 && engagedAt <= t0 + hop, "rate %.0f engaged at %u, source at %zu, hop %u", rate, engagedAt, t0,
               hop);
        CHECKF(seenToPass && seenToUpmix, "rate %.0f crossfades seen", rate);
        const n60_upmix_readback rb = G.read();
        CHECKF(rb.state == N60_UPMIX_STATE_UPMIXING && rb.passMix == 0.0f, "rate %.0f back to the upmix (state %u)", rate,
               rb.state);
        CHECKF(rb.passEngagements == 1, "rate %.0f one engagement (%llu)", rate,
               static_cast<unsigned long long>(rb.passEngagements));
        // Fully passing from the moment the first multichannel sample leaves the delay ring (G9): the delayed input, bit for
        // bit, on every lane.
        bool exact = true;
        const size_t from = t0 + L, to = t1 + back - 256;
        for (uint32_t c = 0; c < kCh && exact; ++c)
            for (size_t i = from; i < to && exact; ++i) exact = out[c][i] == in[c][i - L];
        CHECKF(exact, "rate %.0f pass-through is the delayed input bit for bit", rate);
        // Before the source the surrounds carry the upmix, and after the return again.
        double sBefore = 0.0, sAfter = 0.0;
        for (size_t i = t0 / 2; i < t0; ++i) sBefore += double(out[4][i]) * out[4][i];
        for (size_t i = N - static_cast<size_t>(rate * 0.1); i < N; ++i) sAfter += double(out[4][i]) * out[4][i];
        CHECKF(sBefore > 0.0 && sAfter > 0.0, "rate %.0f surrounds carry the upmix before and after", rate);
        // The return crossfade starts no earlier than 2 s after the last surround sample.
        bool held = true;
        for (size_t i = t1 + L; i < t1 + back - 256 && held; ++i) held = out[4][i] == in[4][i - L];
        CHECKF(held, "rate %.0f pass-through holds for 2 s of silence", rate);
    }
}

// The strength ramps: no per-hop step is above the design bound 1 - exp(-hop / (50 ms)), and it reaches the target.
static void testStrengthRamp() {
    for (double rate : kRates) {
        Graph G;
        G.make(rate, params(0.0f, 2, kRoles51, kCh));
        const uint32_t hop = n60_upmix_latency_frames(rate) / 4;
        const double bound = 1.0 - std::exp(-static_cast<double>(hop) / (rate * 0.05));
        rngState = 3;
        const size_t N = static_cast<size_t>(rate * 1.2);
        std::vector<Buf> in = programme(N);
        std::vector<Buf> out(kCh, Buf(hop, 0.0f));
        std::vector<const float *> ip(kCh);
        std::vector<float *> op(kCh);
        float last = 0.0f, maxStep = 0.0f;
        for (size_t pos = 0; pos + hop <= N; pos += hop) {
            if (pos == static_cast<size_t>(rate * 0.4) / hop * hop) CHECKF(post(G, 0, 1.0f) == N60_STATUS_OK, "post strength");
            for (uint32_t c = 0; c < kCh; ++c) {
                ip[c] = in[c].data() + pos;
                op[c] = out[c].data();
            }
            n60_graph_process(G.g, ip.data(), op.data(), hop);
            const float s = G.read().strength;
            maxStep = std::max(maxStep, std::fabs(s - last));
            last = s;
        }
        CHECKF(maxStep <= bound * 1.0001 + 1e-6, "rate %.0f strength step %.5f above the bound %.5f", rate, maxStep, bound);
        CHECKF(last > 0.99f, "rate %.0f strength reached %.4f", rate, last);
    }
}

// A centred (mono) source goes to the centre; uncorrelated noise goes to the surrounds; the LFE lane stays silent.
static void testSteering() {
    for (double rate : kRates) {
        const size_t N = static_cast<size_t>(rate * 1.0);
        const size_t from = N / 2;
        {
            Graph G;
            G.make(rate, params(1.0f, 4, kRoles51, kCh));
            rngState = 17;
            std::vector<Buf> in(kCh, Buf(N, 0.0f));
            Band m(rate);
            for (size_t i = 0; i < N; ++i) in[0][i] = in[1][i] = 0.3f * m.next();
            std::vector<Buf> out;
            G.run(in, out, 512);
            double e[kCh] = {};
            for (uint32_t c = 0; c < kCh; ++c)
                for (size_t i = from; i < N; ++i) e[c] += double(out[c][i]) * out[c][i];
            CHECKF(e[2] > 4.0 * (e[0] + e[1]), "rate %.0f mono source: centre %.3g vs fronts %.3g", rate, e[2], e[0] + e[1]);
            CHECKF(e[4] < 0.01 * e[2] && e[5] < 0.01 * e[2], "rate %.0f mono source: little in the surrounds", rate);
            CHECKF(e[3] == 0.0, "rate %.0f LFE silent", rate);
        }
        {
            Graph G;
            G.make(rate, params(1.0f, 4, kRoles51, kCh));
            rngState = 19;
            std::vector<Buf> in(kCh, Buf(N, 0.0f));
            Band l(rate), r(rate);
            for (size_t i = 0; i < N; ++i) {
                in[0][i] = 0.3f * l.next();
                in[1][i] = 0.3f * r.next();
            }
            std::vector<Buf> out;
            G.run(in, out, 512);
            double e[kCh] = {};
            for (uint32_t c = 0; c < kCh; ++c)
                for (size_t i = from; i < N; ++i) e[c] += double(out[c][i]) * out[c][i];
            CHECKF(e[4] > 0.1 * e[0] && e[5] > 0.1 * e[1], "rate %.0f diffuse source reaches the surrounds (%.3g %.3g vs %.3g)",
                   rate, e[4], e[5], e[0]);
            CHECKF(e[3] == 0.0, "rate %.0f LFE silent", rate);
        }
    }
}

// n60_graph_invalidate_history clears the engine and the delay rings: silence in is exact silence out at once.
static void testHistoryReset() {
    for (double rate : {48000.0, 384000.0}) {
        Graph G;
        G.make(rate, params(1.0f, 6, kRoles51, kCh));
        rngState = 29;
        const size_t N = static_cast<size_t>(rate * 0.5);
        std::vector<Buf> in = programme(N), out;
        G.run(in, out, 512);
        n60_graph_invalidate_history(G.g);
        std::vector<Buf> quiet(kCh, Buf(4096, 0.0f));
        G.run(quiet, out, 512);
        bool silent = true;
        for (uint32_t c = 0; c < kCh; ++c)
            for (float v : out[c]) silent = silent && v == 0.0f;
        CHECKF(silent, "rate %.0f silent after the history reset", rate);
    }
}

// A 7.1.4 layout (12 lanes) builds and runs at 384 kHz with every lane finite.
static void testWideLayout() {
    const float roles[12] = {N60_ROLE_FRONT_LEFT, N60_ROLE_FRONT_RIGHT, N60_ROLE_FRONT_CENTER, N60_ROLE_LFE,
                             N60_ROLE_SIDE_LEFT,  N60_ROLE_SIDE_RIGHT,  N60_ROLE_REAR_LEFT,    N60_ROLE_REAR_RIGHT,
                             N60_ROLE_TOP_FRONT_LEFT, N60_ROLE_TOP_FRONT_RIGHT, N60_ROLE_TOP_REAR_LEFT, N60_ROLE_TOP_REAR_RIGHT};
    Graph G;
    CHECKF(G.make(384000, params(1.0f, 8, roles, 12), 0xFFF, 12) == N60_STATUS_OK, "7.1.4 at 384 kHz");
    rngState = 31;
    std::vector<Buf> in = programme(static_cast<size_t>(384000 * 0.5), 12), out;
    G.run(in, out, 512);
    bool finite = true;
    double heights = 0.0;
    for (uint32_t c = 0; c < 12; ++c)
        for (size_t i = 0; i < out[c].size(); ++i) {
            finite = finite && std::isfinite(out[c][i]);
            if (c >= 8) heights += double(out[c][i]) * out[c][i];
        }
    CHECKF(finite && heights > 0.0, "7.1.4 finite with heights fed");
}

// The Swift headroom model (OutputHeadroomModel, E14 S2) bounds UPMIX at +3 dB over a full-scale lane: per bin the upmix keeps
// the input power, so one output lane carries at most both front lanes' power. That model is a magnitude model (it counts
// all-passes as passive, so a decorrelator's crest factor on noise is outside it); here full-scale tones that push one lane
// hardest (centred, anti-phase, hard-panned) stay under the bound, with a small allowance for the mask's overlap-add.
static void testHeadroomBound() {
    const double kPiD = 3.14159265358979323846;
    for (double rate : {48000.0, 192000.0, 384000.0}) {
        for (int kind = 0; kind < 3; ++kind) {
            Graph G;
            G.make(rate, params(1.0f, 10, kRoles51, kCh));
            const size_t N = static_cast<size_t>(rate * 1.5);
            std::vector<Buf> in(kCh, Buf(N, 0.0f)), out;
            rngState = 37;
            for (size_t i = 0; i < N; ++i) {
                const float t = static_cast<float>(std::sin(2.0 * kPiD * 997.0 * double(i) / rate));
                switch (kind) {
                    case 0: in[0][i] = in[1][i] = t; break;
                    case 1: in[0][i] = t; in[1][i] = -t; break;
                    default: in[0][i] = t; break;
                }
            }
            G.run(in, out, 512);
            double peak = 0.0;
            uint32_t at = 0;
            for (uint32_t c = 0; c < kCh; ++c)
                for (size_t i = N / 3; i < N; ++i)
                    if (std::fabs(out[c][i]) > peak) { peak = std::fabs(out[c][i]); at = c; }
            CHECKF(peak <= std::sqrt(2.0) * 1.12, "rate %.0f input %d: lane %u peak %.3f over the +3 dB bound", rate, kind, at, peak);
        }
    }
}

// A reference model of the pass-through state, sample by sample, from the input alone: x[i] is the fade position at output
// sample i (0 = upmix, 1 = the delayed input), per the contract in n60/graph.h (G9: one latency long, starting at the
// detected input sample).
static std::vector<double> fadeModel(const std::vector<Buf> &in, const uint8_t *watch, uint32_t ch, uint32_t L, uint32_t back) {
    const size_t N = in[0].size();
    std::vector<double> x(N, 0.0);
    uint32_t pos = 0, silence = 0, target = 0;
    for (size_t i = 0; i < N; ++i) {
        bool hit = false;
        for (uint32_t c = 0; c < ch; ++c) hit = hit || (watch[c] && std::fabs(in[c][i]) > N60_UPMIX_PASS_THRESHOLD);
        if (hit) {
            silence = 0;
            target = 1;
        } else if (silence < back && ++silence == back) {
            target = 0;
        }
        if (target) pos = std::min(pos + 1, L);
        else if (pos > 0) --pos;
        x[i] = static_cast<double>(pos) / L;
    }
    return x;
}

// G9: the crossfade to and from the pass-through follows the model exactly. Against a twin graph that never passes through
// (the same front pair, silence elsewhere, so the same upmix), every output sample is, on the front pair, the linear mix
// u + x (d - u) and, on the other lanes, the constant-power mix cos(pi x / 2) u + sin(pi x / 2) d, where u is the twin's
// output and d the input delayed by the latency. The fade is complete before the first multichannel sample is heard, so
// no multichannel content is blended with the upmix, and the fade position moves at most 1 / L per sample both ways.
static void testFadeCurves() {
    const double kPiD = 3.14159265358979323846;
    const uint8_t watch[kCh] = {0, 0, 1, 1, 1, 1};
    for (double rate : kRates) {
        const uint32_t L = n60_upmix_latency_frames(rate);
        const uint32_t back = static_cast<uint32_t>(std::lround(N60_UPMIX_RETURN_SECONDS * rate));
        const size_t t0 = static_cast<size_t>(rate * 0.4), t1 = t0 + static_cast<size_t>(rate * 0.1);
        const size_t N = t1 + back + 2 * L + 1024;
        rngState = 41;
        std::vector<Buf> in = programme(N), twinIn = in;
        for (size_t i = t0; i < t1; ++i) {
            in[2][i] = 0.2f * noise();
            in[5][i] = 0.1f * noise();
        }
        std::vector<Buf> out, u;
        {
            Graph G;
            G.make(rate, params(0.8f, 12, kRoles51, kCh));
            G.run(in, out, 0, 313);
        }
        {
            Graph G;
            G.make(rate, params(0.8f, 12, kRoles51, kCh));
            G.run(twinIn, u, 0, 571);
        }
        const std::vector<double> x = fadeModel(in, watch, kCh, L, back);
        double worst = 0.0, maxStep = 0.0;
        size_t firstPass = 0;
        bool blended = false;
        for (size_t i = 0; i < N; ++i) {
            if (i > 0) maxStep = std::max(maxStep, std::fabs(x[i] - x[i - 1]));
            if (firstPass == 0 && x[i] == 1.0) firstPass = i;
            for (uint32_t c = 0; c < kCh; ++c) {
                const double d = i >= L ? in[c][i - L] : 0.0;
                const double up = u[c][i];
                double want;
                if (x[i] >= 1.0) want = d;
                else if (x[i] <= 0.0) want = up;
                else if (watch[c]) want = std::cos(0.5 * kPiD * x[i]) * up + std::sin(0.5 * kPiD * x[i]) * d;
                else want = up + x[i] * (d - up);
                worst = std::max(worst, std::fabs(want - out[c][i]));
                // Real multichannel content (a non-front lane's delayed input) is never heard blended with the upmix.
                if (watch[c] && d != 0.0 && x[i] < 1.0) blended = true;
            }
        }
        CHECKF(worst < 2e-6, "rate %.0f output differs from the fade model by %.3g", rate, worst);
        CHECKF(firstPass > t0 && firstPass < t0 + L, "rate %.0f fade completes at %zu (source at %zu, latency %u)", rate,
               firstPass, t0, L);
        CHECKF(!blended, "rate %.0f multichannel content blended with the upmix", rate);
        CHECKF(maxStep <= 1.0 / L + 1e-12, "rate %.0f fade step %.3g above 1/L", rate, maxStep);
        CHECKF(x[N - 1] == 0.0, "rate %.0f returned to the upmix", rate);
    }
}

// G10: a non-contiguous lane mask. The six 5.1 roles on lanes {0, 2, 3, 5, 6, 7} of an 8-lane graph give, on those lanes,
// bit for bit what a contiguous 5.1 graph gives on lanes 0..5; the two lanes outside the mask pass untouched with no delay.
static void testSparseMask() {
    const uint32_t map[kCh] = {0, 2, 3, 5, 6, 7};
    const uint64_t mask = (1ull << 0) | (1ull << 2) | (1ull << 3) | (1ull << 5) | (1ull << 6) | (1ull << 7);
    for (double rate : {44100.0, 96000.0, 384000.0}) {
        const size_t N = static_cast<size_t>(rate * 0.6);
        rngState = 43;
        std::vector<Buf> dense = programme(N);
        for (size_t i = static_cast<size_t>(rate * 0.3); i < static_cast<size_t>(rate * 0.35); ++i) dense[4][i] = 0.1f * noise();
        std::vector<Buf> sparse(8, Buf(N, 0.0f));
        for (uint32_t k = 0; k < kCh; ++k) sparse[map[k]] = dense[k];
        for (size_t i = 0; i < N; ++i) {
            sparse[1][i] = 0.25f * noise();
            sparse[4][i] = 0.25f * noise();
        }
        std::vector<Buf> a, b;
        {
            Graph G;
            CHECKF(G.make(rate, params(0.9f, 14, kRoles51, kCh)) == N60_STATUS_OK, "dense build");
            G.run(dense, a, 480);
        }
        {
            Graph G;
            CHECKF(G.make(rate, params(0.9f, 14, kRoles51, kCh), mask, 8) == N60_STATUS_OK, "sparse build at %.0f", rate);
            CHECKF(G.read().laneCount == kCh, "sparse lane count");
            G.run(sparse, b, 0, 4111);
            CHECKF(G.read().passEngagements == 1, "rate %.0f sparse pass-through engaged once", rate);
        }
        bool same = true;
        for (uint32_t k = 0; k < kCh && same; ++k) same = std::memcmp(a[k].data(), b[map[k]].data(), sizeof(float) * N) == 0;
        CHECKF(same, "rate %.0f sparse-mask lanes differ from the dense layout", rate);
        const bool untouched = std::memcmp(b[1].data(), sparse[1].data(), sizeof(float) * N) == 0
                               && std::memcmp(b[4].data(), sparse[4].data(), sizeof(float) * N) == 0;
        CHECKF(untouched, "rate %.0f lanes outside the mask changed", rate);
    }
}

// G10: a republish while passing through. The new snapshot warms on the live input, so it takes over already passing
// through: once the rebuild is done the output is again the delayed input bit for bit, and the readback says PASSING.
static void testRepublishWhilePassing() {
    for (double rate : {48000.0, 192000.0, 384000.0}) {
        Graph G;
        G.make(rate, params(0.6f, 16, kRoles51, kCh));
        const uint32_t L = n60_upmix_latency_frames(rate);
        const size_t N = static_cast<size_t>(rate * 1.8);
        rngState = 47;
        std::vector<Buf> in = programme(N);
        for (size_t i = 0; i < N; ++i) in[4][i] = 0.1f * noise();  // multichannel throughout
        std::vector<Buf> out(kCh, Buf(N, 0.0f));
        std::vector<const float *> ip(kCh);
        std::vector<float *> op(kCh);
        const size_t publishAt = static_cast<size_t>(rate * 0.3) / 512 * 512;
        Buf p2 = params(0.3f, 16, kRoles51, kCh);
        size_t pos = 0;
        while (pos < N) {
            const uint32_t n = static_cast<uint32_t>(std::min<size_t>(512, N - pos));
            if (pos == publishAt) {
                CHECKF(G.read().state == N60_UPMIX_STATE_PASSING, "rate %.0f passing before the publish", rate);
                G.st[0].params = p2.data();
                CHECKF(n60_graph_publish(G.g, &G.d) == N60_STATUS_OK, "rate %.0f publish", rate);
            }
            for (uint32_t c = 0; c < kCh; ++c) {
                ip[c] = in[c].data() + pos;
                op[c] = out[c].data() + pos;
            }
            n60_graph_process(G.g, ip.data(), op.data(), n);
            n60_graph_collect(G.g);
            pos += n;
        }
        const n60_upmix_readback rb = G.read();
        CHECKF(rb.state == N60_UPMIX_STATE_PASSING && rb.passMix == 1.0f && rb.strength < 0.31f,
               "rate %.0f new snapshot passing (state %u strength %.3f)", rate, rb.state, rb.strength);
        bool exact = true;
        for (uint32_t c = 0; c < kCh && exact; ++c)
            for (size_t i = static_cast<size_t>(rate * 1.4); i < N && exact; ++i) exact = out[c][i] == in[c][i - L];
        CHECKF(exact, "rate %.0f pass-through exact after the republish", rate);
    }
}

// G10: NaN and Inf on a front lane (0) and a non-front lane (4) in each of the four pass-through states. The engine reads a
// non-finite input as 0 and the detector reads NaN as quiet and +Inf as loud, so the output must equal, bit for bit, a twin
// fed 0 (NaN, or Inf on the front pair) or 1.0 (Inf on a non-front lane) at that sample, except the poisoned lane at the
// sample the delay ring hands it back (one latency later), where the delayed value itself may be heard.
static void testNonFinite() {
    const float kInf = INFINITY, kNaN = NAN;
    for (double rate : {48000.0, 384000.0}) {
        const uint32_t L = n60_upmix_latency_frames(rate);
        const uint32_t back = static_cast<uint32_t>(std::lround(N60_UPMIX_RETURN_SECONDS * rate));
        const size_t t0 = static_cast<size_t>(rate * 0.35), t1 = t0 + static_cast<size_t>(rate * 0.05);
        // The poison sample for each state (the source on lane 2 from t0 to t1; the return starts 2 s after it stops).
        const size_t at[4] = {t0 / 2, t0 + L / 2, t0 + 2 * L, t1 + back + L / 2};
        const uint32_t expect[4] = {N60_UPMIX_STATE_UPMIXING, N60_UPMIX_STATE_TO_PASS, N60_UPMIX_STATE_PASSING,
                                    N60_UPMIX_STATE_TO_UPMIX};
        rngState = 53;
        std::vector<Buf> base = programme(t1 + back + 2 * L);
        for (size_t i = t0; i < t1; ++i) base[2][i] = 0.2f + 0.1f * noise();  // above the threshold throughout
        const size_t N = base[0].size();
        for (int state = 0; state < 4; ++state) {
            std::vector<Buf> b;
            for (uint32_t lane : {0u, 4u}) {
                for (int inf = 0; inf < 2; ++inf) {
                    std::vector<Buf> in = base, twin = base;
                    in[lane][at[state]] = inf ? kInf : kNaN;
                    twin[lane][at[state]] = (inf && lane == 4) ? 1.0f : 0.0f;
                    std::vector<Buf> a(kCh, Buf(N, 0.0f));
                    {
                        Graph G;
                        G.make(rate, params(0.7f, 18, kRoles51, kCh));
                        // Run up to the poison, read the state there, then the rest.
                        std::vector<const float *> ip(kCh);
                        std::vector<float *> op(kCh);
                        size_t pos = 0;
                        while (pos < N) {
                            const size_t stop = pos < at[state] ? at[state] : N;
                            const uint32_t n = static_cast<uint32_t>(std::min<size_t>(kMaxBlock, stop - pos));
                            for (uint32_t c = 0; c < kCh; ++c) {
                                ip[c] = in[c].data() + pos;
                                op[c] = a[c].data() + pos;
                            }
                            n60_graph_process(G.g, ip.data(), op.data(), n);
                            pos += n;
                            if (pos == at[state])
                                CHECKF(G.read().state == expect[state], "rate %.0f state %u before the poison, want %u", rate,
                                       G.read().state, expect[state]);
                        }
                    }
                    {
                        Graph G;
                        G.make(rate, params(0.7f, 18, kRoles51, kCh));
                        G.run(twin, b, kMaxBlock);
                    }
                    bool same = true;
                    size_t where = 0;
                    uint32_t lc = 0;
                    for (uint32_t c = 0; c < kCh && same; ++c)
                        for (size_t i = 0; i < N && same; ++i) {
                            if (c == lane && i == at[state] + L) continue;
                            if (std::memcmp(&a[c][i], &b[c][i], sizeof(float)) != 0) {
                                same = false;
                                where = i;
                                lc = c;
                            }
                        }
                    CHECKF(same, "rate %.0f state %d lane %u %s: differs from the twin at lane %u sample %zu (poison at %zu)",
                           rate, state, lane, inf ? "Inf" : "NaN", lc, where, at[state]);
                }
            }
        }
    }
}

int main() {
    testHeadroomBound();
    testRefusals();
    testLatency();
    testBlockSizes();
    testPassThrough();
    testStrengthRamp();
    testSteering();
    testHistoryReset();
    testWideLayout();
    testFadeCurves();
    testSparseMask();
    testRepublishWhilePassing();
    testNonFinite();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("n60core upmix stage: ok");
    return 0;
}
