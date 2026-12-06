// E35 S2: behavioural tests for the CROSSTALK stage (graph ABI v58), a two-in two-out FIR crosstalk canceller.
// Covers the parameter contract (refusals, live and topology posts), the reported latency, strength 0 as a bit-exact
// delay, strength 1 against a direct double-precision 2x2 convolution at any block size, the strength mix, separation at
// the ears through a measured plant at the eight standard rates, a click-free filter swap while playing, history reset
// and shedding, and the spread partition work at the design length (E35 S3, G7). Everything is deterministic (seeded xorshift).
#include "n60/graph.h"
#include "n60/xtc.h"

#include <algorithm>
#include <cmath>
#include <complex>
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
static const double kPi = 3.14159265358979323846;
static const uint32_t kPart = 256;
static const uint32_t kMaxBlock = 8192;
static const uint32_t kId = 7;

static uint32_t rngState = 11;
static float noise() {
    rngState ^= rngState << 13;
    rngState ^= rngState >> 17;
    rngState ^= rngState << 5;
    return static_cast<float>(static_cast<double>(rngState) / 4294967296.0 - 0.5);
}

// Parameter list: T, m, strength, headroom, then the four filters (AA, AB, BA, BB).
static Buf params(uint32_t T, uint32_t m, float strength, float headroom, const Buf &filters) {
    Buf p = {static_cast<float>(T), static_cast<float>(m), strength, headroom};
    p.insert(p.end(), filters.begin(), filters.end());
    return p;
}

static Buf randomFilters(uint32_t T) {
    Buf f(4 * size_t(T));
    const float scale = 1.0f / std::sqrt(static_cast<float>(T));
    for (float &v : f) v = noise() * scale;
    return f;
}

struct Graph {
    n60_graph *g = nullptr;
    n60_stage_desc st{};
    n60_graph_desc d{};
    Buf p;
    double rate = 48000;

    n60_status make(double r, const Buf &prm, uint32_t flags = 0) {
        rate = r;
        p = prm;
        std::memset(&st, 0, sizeof st);
        st.structSize = sizeof st;
        st.kind = N60_STAGE_CROSSTALK;
        st.stageId = kId;
        st.laneA = 0;
        st.laneB = 1;
        st.params = p.data();
        st.paramCount = static_cast<uint32_t>(p.size());
        st.flags = flags;
        std::memset(&d, 0, sizeof d);
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = kMaxBlock;
        d.inputChannels = d.outputChannels = 2;
        d.stages = &st;
        d.stageCount = 1;
        return n60_graph_build(&d, &g);
    }
    n60_status publish(const Buf &prm) {
        p = prm;
        st.params = p.data();
        st.paramCount = static_cast<uint32_t>(p.size());
        return n60_graph_publish(g, &d);
    }
    // Runs a whole signal through the graph in blocks of `block` frames (or the sizes in `sizes`, cycled).
    void run(const Buf &a, const Buf &b, Buf &oa, Buf &ob, uint32_t block, const std::vector<uint32_t> *sizes = nullptr) {
        oa.assign(a.size(), 0.0f);
        ob.assign(b.size(), 0.0f);
        size_t pos = 0, k = 0;
        while (pos < a.size()) {
            uint32_t n = sizes ? (*sizes)[k++ % sizes->size()] : block;
            if (n > a.size() - pos) n = static_cast<uint32_t>(a.size() - pos);
            const float *ip[2] = {a.data() + pos, b.data() + pos};
            float *op[2] = {oa.data() + pos, ob.data() + pos};
            const n60_status s = n60_graph_process(g, ip, op, n);
            CHECKF(s == N60_STATUS_OK, "process status %d", s);
            pos += n;
        }
    }
    ~Graph() {
        if (g) n60_graph_retire(g);
    }
};

static n60_status post(Graph &G, uint32_t index, float value) {
    n60_param_record r = {kId, index, value, 0};
    return n60_graph_post_params(G.g, &r, 1);
}

// c[o][n] = sum_k f(o, i)[k] x_i[n - k - 256] in double precision.
static void directConv(const Buf &f, uint32_t T, const Buf &xa, const Buf &xb, std::vector<double> &ca,
                       std::vector<double> &cb) {
    const size_t N = xa.size();
    ca.assign(N, 0.0);
    cb.assign(N, 0.0);
    const float *fAA = f.data(), *fAB = fAA + T, *fBA = fAB + T, *fBB = fBA + T;
    for (size_t n = kPart; n < N; ++n) {
        double sa = 0.0, sb = 0.0;
        const size_t top = n - kPart;
        for (uint32_t k = 0; k < T && k <= top; ++k) {
            const double a = xa[top - k], b = xb[top - k];
            sa += fAA[k] * a + fAB[k] * b;
            sb += fBA[k] * a + fBB[k] * b;
        }
        ca[n] = sa;
        cb[n] = sb;
    }
}

static void testRefusals() {
    const Buf f8 = randomFilters(8);
    {
        Graph G;
        const Buf old = {0.5f, 0.0f};
        CHECKF(G.make(48000, old) == N60_STATUS_BAD_ARGUMENT, "the v4 two-value list is refused");
    }
    struct Bad {
        Buf p;
        const char *what;
    };
    Buf nanTap = params(8, 2, 1, 6, f8);
    nanTap[4 + 13] = NAN;
    Buf shortList = params(8, 2, 1, 6, f8);
    shortList.pop_back();
    const Bad bad[] = {
        {params(8, 2, 1, 6, f8), nullptr},
        {{0, 0, 1, 6}, "zero taps"},
        {{8.5f, 0, 1, 6}, "fractional taps"},
        {params(8, 8, 1, 6, f8), "m == T"},
        {params(8, 2, 1.5f, 6, f8), "strength above 1"},
        {params(8, 2, -0.1f, 6, f8), "negative strength"},
        {params(8, 2, 1, 61, f8), "headroom above 60 dB"},
        {params(8, 2, 1, -1, f8), "negative headroom"},
        {nanTap, "NaN tap"},
        {shortList, "short tap list"},
    };
    for (const Bad &b : bad) {
        Graph G;
        const n60_status s = G.make(48000, b.p);
        if (b.what == nullptr) {
            CHECKF(s == N60_STATUS_OK, "valid list builds (%d)", s);
        } else {
            CHECKF(s == N60_STATUS_BAD_ARGUMENT, "%s is refused (%d)", b.what, s);
        }
    }
    Graph G;
    CHECKF(G.make(48000, params(8, 2, 1, 6, f8)) == N60_STATUS_OK, "build");
    for (uint32_t i : {0u, 1u, 3u, 4u, 20u}) {
        CHECKF(post(G, i, 1.0f) == N60_STATUS_UNSUPPORTED, "post to topology index %u is unsupported", i);
    }
    CHECKF(post(G, 2, 1.5f) == N60_STATUS_BAD_ARGUMENT, "strength 1.5 is refused");
    CHECKF(post(G, 2, 0.25f) == N60_STATUS_OK, "strength is live");
}

static void testLatencyAndDelay() {
    for (uint32_t m : {0u, 1u, 300u, 999u}) {
        Graph G;
        CHECKF(G.make(48000, params(1000, m, 0, 0, randomFilters(1000))) == N60_STATUS_OK, "build m %u", m);
        CHECKF(n60_graph_latency_frames(G.g) == kPart + m, "latency %u for m %u", n60_graph_latency_frames(G.g), m);
        Buf a(6000), b(6000), oa, ob;
        for (size_t i = 0; i < a.size(); ++i) {
            a[i] = noise();
            b[i] = noise();
        }
        G.run(a, b, oa, ob, 333);
        bool exact = true;
        for (size_t n = 0; n < a.size(); ++n) {
            const float ea = n >= kPart + m ? a[n - kPart - m] : 0.0f;
            const float eb = n >= kPart + m ? b[n - kPart - m] : 0.0f;
            if (oa[n] != ea || ob[n] != eb) exact = false;
        }
        CHECKF(exact, "strength 0 is a bit-exact delay of 256 + %u frames", m);
    }
}

static void testConvolution() {
    const uint32_t T = 1000, m = 300;
    const Buf f = randomFilters(T);
    Buf a(7000), b(7000);
    for (size_t i = 0; i < a.size(); ++i) {
        a[i] = noise();
        b[i] = noise();
    }
    std::vector<double> ca, cb;
    directConv(f, T, a, b, ca, cb);
    Buf ref0a, ref0b;
    {
        Graph G;
        CHECKF(G.make(48000, params(T, m, 1, 0, f)) == N60_STATUS_OK, "build");
        G.run(a, b, ref0a, ref0b, 4096);
        double err = 0.0;
        for (size_t n = 0; n < a.size(); ++n) {
            err = std::fmax(err, std::fabs(ref0a[n] - ca[n]));
            err = std::fmax(err, std::fabs(ref0b[n] - cb[n]));
        }
        CHECKF(err < 2e-5, "strength 1 matches the direct 2x2 convolution (max error %g)", err);
    }
    const std::vector<uint32_t> sizes = {1, 37, 255, 256, 257, 1000, 3, 512};
    {
        Graph G;
        CHECKF(G.make(48000, params(T, m, 1, 0, f)) == N60_STATUS_OK, "build");
        Buf oa, ob;
        G.run(a, b, oa, ob, 0, &sizes);
        CHECKF(oa == ref0a && ob == ref0b, "the output does not depend on the block sizes");
    }
    {
        Graph G;
        CHECKF(G.make(48000, params(T, m, 0.5f, 0, f)) == N60_STATUS_OK, "build");
        Buf oa, ob;
        G.run(a, b, oa, ob, 512);
        double err = 0.0;
        for (size_t n = kPart + m; n < a.size(); ++n) {
            const double da = a[n - kPart - m], db = b[n - kPart - m];
            err = std::fmax(err, std::fabs(oa[n] - (da + 0.5 * (ca[n] - da))));
            err = std::fmax(err, std::fabs(ob[n] - (db + 0.5 * (cb[n] - db))));
        }
        CHECKF(err < 2e-5, "strength 0.5 is the mix of the delayed input and the canceller (max error %g)", err);
    }
    {
        // A live strength post reaches its target after the ramp and keeps the history.
        Graph G;
        CHECKF(G.make(48000, params(T, m, 0, 0, f)) == N60_STATUS_OK, "build");
        Buf half = Buf(a.begin(), a.begin() + 3000), halfB = Buf(b.begin(), b.begin() + 3000), oa, ob;
        G.run(half, halfB, oa, ob, 500);
        CHECKF(post(G, 2, 1.0f) == N60_STATUS_OK, "post strength");
        Buf restA(a.begin() + 3000, a.end()), restB(b.begin() + 3000, b.end());
        G.run(restA, restB, oa, ob, 500);
        double err = 0.0;
        for (size_t n = 3000; n < oa.size(); ++n) {
            err = std::fmax(err, std::fabs(oa[n] - ca[n + 3000]));
            err = std::fmax(err, std::fabs(ob[n] - cb[n + 3000]));
        }
        CHECKF(err < 2e-5, "after the ramp the output is the canceller (max error %g)", err);
    }
}

// Ear signals through an integer-delay plant: ear e = own speaker at `onset`, other speaker x g at onset + D.
static void ears(const Buf &yA, const Buf &yB, uint32_t onset, uint32_t D, double g, Buf &eL, Buf &eR) {
    const size_t N = yA.size() + onset + D;
    eL.assign(N, 0.0f);
    eR.assign(N, 0.0f);
    for (size_t n = 0; n < yA.size(); ++n) {
        eL[n + onset] += yA[n];
        eR[n + onset] += yB[n];
        eL[n + onset + D] += static_cast<float>(g * yB[n]);
        eR[n + onset + D] += static_cast<float>(g * yA[n]);
    }
}

static double power(const Buf &x, double f, double fs) {
    double re = 0.0, im = 0.0;
    const double w = -2.0 * kPi * f / fs;
    for (size_t i = 0; i < x.size(); ++i) {
        if (x[i] == 0.0f) continue;
        re += x[i] * std::cos(w * static_cast<double>(i));
        im += x[i] * std::sin(w * static_cast<double>(i));
    }
    return re * re + im * im;
}

// Own-ear over other-ear power, summed over 32 log-spaced frequencies in 200 Hz .. min(8 kHz, 0.45 fs).
static double separationDb(const Buf &own, const Buf &other, double fs) {
    const double hi = std::fmin(8000.0, 0.45 * fs);
    double po = 0.0, pt = 0.0;
    for (int k = 0; k < 32; ++k) {
        const double f = 200.0 * std::pow(hi / 200.0, k / 31.0);
        po += power(own, f, fs);
        pt += power(other, f, fs);
    }
    return 10.0 * std::log10(po / pt);
}

// Edge shapes: T below one partition, T = 1, exact multiples of 256, and the largest T with the largest m. Strength 0.5
// against a direct double-precision mix; the filters are sparse so the reference stays cheap at T = 32768.
static void testEdgeShapes() {
    struct Shape { uint32_t T, m; };
    const Shape shapes[] = {{1, 0}, {2, 1}, {255, 254}, {256, 0}, {256, 255}, {257, 256}, {512, 511}, {32768, 32767}};
    const std::vector<uint32_t> sizes = {1, 8192, 37, 255, 256, 257, 4096, 3, 512};
    for (const Shape &sh : shapes) {
        const uint32_t T = sh.T, m = sh.m;
        Buf f(4 * size_t(T), 0.0f);
        std::vector<uint32_t> at = {0, T - 1, T / 2, T / 3};
        for (uint32_t filter = 0; filter < 4; ++filter)
            for (uint32_t k : at) f[size_t(filter) * T + k] = noise();
        const size_t N = T + kPart + m + 3000;
        Buf a(N), b(N);
        for (size_t i = 0; i < N; ++i) {
            a[i] = noise();
            b[i] = noise();
        }
        Graph G;
        CHECKF(G.make(384000, params(T, m, 0.5f, 0, f)) == N60_STATUS_OK, "build T %u m %u", T, m);
        CHECKF(n60_graph_latency_frames(G.g) == kPart + m, "latency T %u m %u", T, m);
        Buf oa, ob;
        G.run(a, b, oa, ob, 0, &sizes);
        std::sort(at.begin(), at.end());
        at.erase(std::unique(at.begin(), at.end()), at.end());
        double err = 0.0;
        for (size_t n = 0; n < N; ++n) {
            double ca = 0.0, cb = 0.0, da = 0.0, db = 0.0;
            if (n >= kPart) {
                const size_t top = n - kPart;
                for (uint32_t k : at) {
                    if (k > top) continue;
                    const double xa = a[top - k], xb = b[top - k];
                    ca += f[k] * xa + f[size_t(T) + k] * xb;
                    cb += f[2 * size_t(T) + k] * xa + f[3 * size_t(T) + k] * xb;
                }
            }
            if (n >= kPart + m) {
                da = a[n - kPart - m];
                db = b[n - kPart - m];
            }
            err = std::fmax(err, std::fabs(oa[n] - (da + 0.5 * (ca - da))));
            err = std::fmax(err, std::fabs(ob[n] - (db + 0.5 * (cb - db))));
        }
        CHECKF(err < 2e-5, "T %u m %u: strength 0.5 matches the direct mix (max error %g)", T, m, err);
    }
}

static void testSeparation() {
    for (double fs : kRates) {
        n60_xtc_options o{};
        o.struct_size = sizeof o;
        CHECKF(n60_xtc_defaults(fs, &o) == N60_XTC_OK, "defaults at %.0f", fs);
        o.strength = 1.0;
        const uint32_t T = o.tap_count;
        const uint32_t onset = static_cast<uint32_t>(std::lround(0.002 * fs));
        const uint32_t D = static_cast<uint32_t>(std::lround(0.00025 * fs));
        const double g = 0.8;
        const uint32_t L = onset + D + 1;
        Buf ll(L, 0.0f), lr(L, 0.0f), rl(L, 0.0f), rr(L, 0.0f);
        ll[onset] = rr[onset] = 1.0f;
        lr[onset + D] = rl[onset + D] = static_cast<float>(g);
        n60_xtc_responses resp{};
        resp.struct_size = sizeof resp;
        resp.length = L;
        resp.left_speaker_left_ear = ll.data();
        resp.left_speaker_right_ear = lr.data();
        resp.right_speaker_left_ear = rl.data();
        resp.right_speaker_right_ear = rr.data();
        Buf f(4 * size_t(T));
        n60_xtc_info info{};
        info.struct_size = sizeof info;
        CHECKF(n60_xtc_design_measured(&o, &resp, f.data(), f.size(), &info) == N60_XTC_OK, "design at %.0f", fs);
        const uint32_t m = info.latency_frames;
        const size_t N = size_t(T) + kPart + m + 64;
        Buf a(N, 0.0f), z(N, 0.0f);
        a[0] = 1.0f;
        double sep[2];
        for (int s = 0; s < 2; ++s) {
            Graph G;
            CHECKF(G.make(fs, params(T, m, s == 0 ? 0.0f : 1.0f, static_cast<float>(info.headroom_db), f)) ==
                       N60_STATUS_OK,
                   "build at %.0f", fs);
            Buf yA, yB, eL, eR;
            G.run(a, z, yA, yB, 1024);
            ears(yA, yB, onset, D, g, eL, eR);
            sep[s] = separationDb(eL, eR, fs);
        }
        CHECKF(sep[1] >= 12.0, "rate %.0f: separation through the graph %.1f dB (want >= 12)", fs, sep[1]);
        CHECKF(sep[1] >= sep[0] + 10.0, "rate %.0f: canceller %.1f dB against off %.1f dB", fs, sep[1], sep[0]);
        CHECKF(std::fabs(sep[1] - info.predicted_separation_db) < 3.0,
               "rate %.0f: graph separation %.1f dB near the designer's prediction %.1f dB", fs, sep[1],
               info.predicted_separation_db);
    }
}

// Largest second difference: a tone's is w^2 times its amplitude, a step or a corner (a click) stands far above it.
static double maxStep(const Buf &x, size_t from, size_t to) {
    double s = 0.0;
    for (size_t n = from + 2; n < to; ++n) s = std::fmax(s, std::fabs(x[n] - 2.0 * x[n - 1] + x[n - 2]));
    return s;
}

static void testSwap() {
    const double fs = 48000;
    n60_xtc_options o{};
    o.struct_size = sizeof o;
    n60_xtc_defaults(fs, &o);
    const uint32_t T = o.tap_count;
    Buf f30(4 * size_t(T)), f20(4 * size_t(T));
    n60_xtc_geometry g30{}, g20{};
    n60_xtc_geometry_symmetric(30, 2, &g30);
    n60_xtc_geometry_symmetric(20, 2, &g20);
    n60_xtc_info i30{}, i20{};
    i30.struct_size = i20.struct_size = sizeof i30;
    CHECKF(n60_xtc_design_model(&o, &g30, f30.data(), f30.size(), &i30) == N60_XTC_OK, "design 30");
    CHECKF(n60_xtc_design_model(&o, &g20, f20.data(), f20.size(), &i20) == N60_XTC_OK, "design 20");
    const uint32_t m = i30.latency_frames;
    Graph G;
    CHECKF(G.make(fs, params(T, m, 1, static_cast<float>(i30.headroom_db), f30)) == N60_STATUS_OK, "build");
    const size_t N = static_cast<size_t>(fs * 1.5) / 512 * 512;  // whole 512-frame blocks
    Buf a(N), b(N), oa(N), ob(N);
    for (size_t n = 0; n < N; ++n) {
        a[n] = static_cast<float>(0.25 * std::sin(2.0 * kPi * 700.0 * n / fs));
        b[n] = static_cast<float>(0.25 * std::sin(2.0 * kPi * 700.0 * n / fs + 1.0));
    }
    const size_t swapAt = static_cast<size_t>(fs * 0.5);
    for (size_t pos = 0; pos < N; pos += 512) {
        if (pos == swapAt - swapAt % 512) {
            CHECKF(G.publish(params(T, m, 1, static_cast<float>(i20.headroom_db), f20)) == N60_STATUS_OK, "publish");
        }
        const float *ip[2] = {a.data() + pos, b.data() + pos};
        float *op[2] = {oa.data() + pos, ob.data() + pos};
        CHECKF(n60_graph_process(G.g, ip, op, 512) == N60_STATUS_OK, "process");
    }
    const size_t settle = T + kPart + m + 2048;
    const double before = std::fmax(maxStep(oa, settle, swapAt), maxStep(ob, settle, swapAt));
    const double after = std::fmax(maxStep(oa, N - static_cast<size_t>(fs * 0.3), N), maxStep(ob, N - static_cast<size_t>(fs * 0.3), N));
    const double during = std::fmax(maxStep(oa, swapAt - 1024, N), maxStep(ob, swapAt - 1024, N));
    // Fresh graphs with each design: the output is the old design's until the swap and the new one's once the silent warm
    // (T + 256 frames) and the graph's crossfade are over.
    Graph R1, R2;
    CHECKF(R1.make(fs, params(T, m, 1, 0, f30)) == N60_STATUS_OK && R2.make(fs, params(T, m, 1, 0, f20)) == N60_STATUS_OK,
           "reference builds");
    Buf r1a, r1b, r2a, r2b;
    R1.run(a, b, r1a, r1b, 512);
    R2.run(a, b, r2a, r2b, 512);
    bool old = true, fresh = true;
    for (size_t n = 0; n < swapAt; ++n) old = old && oa[n] == r1a[n] && ob[n] == r1b[n];
    const size_t done = swapAt + T + kPart + static_cast<size_t>(fs * 0.05);
    for (size_t n = done; n < N; ++n) fresh = fresh && oa[n] == r2a[n] && ob[n] == r2b[n];
    CHECKF(old, "until the swap the output is the old design's");
    CHECKF(fresh, "after the warm and the crossfade the output is the new design's, with its history complete");
    CHECKF(before > 0.0 && after > 0.0, "the tone is heard (%g, %g)", before, after);
    // The graph's equal-power crossfade may lift the sum of two uncorrelated-phase signals by up to sqrt(2); a click (a step
    // or a corner) would stand far above that.
    CHECKF(during <= 1.5 * std::fmax(before, after), "no click at the swap: max second difference %g against %g / %g", during, before,
           after);
}

static void testHistoryReset() {
    const uint32_t T = 700, m = 123;
    const Buf f = randomFilters(T);
    Buf imp(4000, 0.0f), zero(4000, 0.0f), fresh, freshB;
    imp[0] = 1.0f;
    {
        Graph G;
        CHECKF(G.make(96000, params(T, m, 1, 0, f)) == N60_STATUS_OK, "build");
        G.run(imp, zero, fresh, freshB, 256);
    }
    Graph G;
    CHECKF(G.make(96000, params(T, m, 1, 0, f)) == N60_STATUS_OK, "build");
    Buf a(1337), b(1337), oa, ob;
    for (size_t i = 0; i < a.size(); ++i) {
        a[i] = noise();
        b[i] = noise();
    }
    G.run(a, b, oa, ob, 191);
    n60_graph_invalidate_history(G.g);
    G.run(imp, zero, oa, ob, 256);
    CHECKF(oa == fresh && ob == freshB, "after invalidate_history the stage behaves as freshly built");
}

static void testShed() {
    const uint32_t T = 1000, m = 300;
    Graph G;
    CHECKF(G.make(48000, params(T, m, 1, 0, randomFilters(T))) == N60_STATUS_OK, "build");
    CHECKF(post(G, N60_PARAM_SHED, 1.0f) == N60_STATUS_OK, "shed");
    Buf a(48000), b(48000), oa, ob;
    for (size_t i = 0; i < a.size(); ++i) {
        a[i] = noise();
        b[i] = noise();
    }
    G.run(a, b, oa, ob, 512);
    uint32_t state = 99;
    CHECKF(n60_graph_read_shed(G.g, kId, &state) == N60_STATUS_OK && state == N60_SHED_SHED, "shed state %u", state);
    bool exact = true;
    for (size_t n = 24000; n < a.size(); ++n) {
        if (oa[n] != a[n - kPart - m] || ob[n] != b[n - kPart - m]) exact = false;
    }
    CHECKF(exact, "a shed canceller passes its input delayed by 256 + m");
    CHECKF(n60_graph_latency_frames(G.g) == kPart + m, "shedding keeps the latency");
}

// E35 S3 (G7): the multiply-accumulates of the older partitions are spread over a partition's callbacks. At the design length
// for each standard rate (40 ms of taps rounded up to a power of two: 2,048 to 16,384), the output at a 16-frame block and
// at irregular blocks is bit-identical to one large block, and matches the direct double-precision convolution over the
// last frames, where every partition of the filters is in use.
static void testSpreadAtDesignLength() {
    for (double fs : kRates) {
        uint32_t T = 256;
        while (T < 0.04 * fs) T *= 2;
        const uint32_t m = T / 2;
        const Buf f = randomFilters(T);
        const size_t N = size_t(T) + 3 * kPart + 1000;
        Buf a(N), b(N);
        for (size_t i = 0; i < N; ++i) {
            a[i] = noise();
            b[i] = noise();
        }
        Buf bigA, bigB, tinyA, tinyB, oddA, oddB;
        {
            Graph G;
            CHECKF(G.make(fs, params(T, m, 1, 0, f)) == N60_STATUS_OK, "build at %.0f", fs);
            G.run(a, b, bigA, bigB, kMaxBlock);
        }
        {
            Graph G;
            CHECKF(G.make(fs, params(T, m, 1, 0, f)) == N60_STATUS_OK, "build at %.0f", fs);
            G.run(a, b, tinyA, tinyB, 16);
        }
        {
            const std::vector<uint32_t> sizes = {16, 1, 223, 9, 256, 31, 2048, 17};
            Graph G;
            CHECKF(G.make(fs, params(T, m, 1, 0, f)) == N60_STATUS_OK, "build at %.0f", fs);
            G.run(a, b, oddA, oddB, 0, &sizes);
        }
        CHECKF(tinyA == bigA && tinyB == bigB, "%.0f Hz, %u taps: 16-frame blocks give the same output as one block", fs, T);
        CHECKF(oddA == bigA && oddB == bigB, "%.0f Hz, %u taps: irregular blocks give the same output as one block", fs, T);
        // Direct convolution over the last 512 frames only (the full sum costs N T operations per frame).
        const float *fAA = f.data(), *fAB = fAA + T, *fBA = fAB + T, *fBB = fBA + T;
        double err = 0.0, peak = 0.0;
        for (size_t n = N - 512; n < N; ++n) {
            const size_t top = n - kPart;
            double sa = 0.0, sb = 0.0;
            for (uint32_t k = 0; k < T; ++k) {
                const double xa = a[top - k], xb = b[top - k];
                sa += fAA[k] * xa + fAB[k] * xb;
                sb += fBA[k] * xa + fBB[k] * xb;
            }
            err = std::fmax(err, std::fmax(std::fabs(bigA[n] - sa), std::fabs(bigB[n] - sb)));
            peak = std::fmax(peak, std::fmax(std::fabs(sa), std::fabs(sb)));
        }
        CHECKF(err < 2e-5 && peak > 0.1, "%.0f Hz, %u taps: matches the direct convolution (max error %g, peak %g)", fs, T,
               err, peak);
    }
}

int main() {
    testRefusals();
    testLatencyAndDelay();
    testConvolution();
    testSpreadAtDesignLength();
    testEdgeShapes();
    testSeparation();
    testSwap();
    testHistoryReset();
    testShed();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("xtc stage: all passed\n");
    return 0;
}
