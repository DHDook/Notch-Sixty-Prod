// E38 I10 S32 (graph ABI v66, measure ABI v28): the upward mode of the compressor at the eight standard rates. Checks the
// 20-value block with mode 0 against the 17-value block (bit for bit) and against frozen v65 output hashes, the static law
// against the public measure function and an independent double model, the lift bounds, onsets with and without lookahead,
// mix, live mode and boost/floor edits, forced feed-forward, program-dependent release, the excluded lane, distortion, the
// boost readback (and an old-size struct), analogue-time rate agreement, bit-identical reruns and the lift after a
// rebuild. Parameters: thr, ratio, knee, attack, release, makeup, topology, pdr, hp, linked, mix, link, detector, window,
// lookahead, listen, excluded lane, mode, max boost, floor.
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"
#include "n60/measure.h"

namespace {
int failures = 0;
void check(bool ok, double rate, const char *what, double a = 0, double b = 0) {
    if (!ok) { std::printf("FAIL %s at %.0f (%g, %g)\n", what, rate, a, b); ++failures; }
}

struct Comp {
    float p[20] = {-30, 2, 6, 1, 200, 0, 0, 0, 0, 0, 100, 100, 1, 20, 0, 0, 0, 1, 10, -60};
};

n60_graph *build(double rate, const float *p, uint32_t count, uint32_t channels, n60_status *st = nullptr) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = N60_STAGE_COMPRESSOR;
    s.stageId = 5;
    s.laneA = N60_LANE_ALL;
    s.params = p;
    s.paramCount = count;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 4096;
    d.inputChannels = d.outputChannels = channels;
    d.stages = &s;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    const n60_status r = n60_graph_build(&d, &g);
    if (st) *st = r;
    return r == N60_STATUS_OK ? g : nullptr;
}

using Lanes = std::vector<std::vector<float>>;

void runInto(n60_graph *g, const Lanes &in, Lanes &out, size_t from, size_t to, uint32_t block) {
    const size_t ch = in.size();
    for (size_t off = from; off < to; off += block) {
        const uint32_t m = (uint32_t)std::min<size_t>(block, to - off);
        const float *ip[N60_GRAPH_MAX_CHANNELS];
        float *op[N60_GRAPH_MAX_CHANNELS];
        for (size_t c = 0; c < ch; ++c) { ip[c] = in[c].data() + off; op[c] = out[c].data() + off; }
        n60_graph_process(g, ip, op, m);
    }
}

Lanes renderOnce(double rate, const float *p, uint32_t count, const Lanes &in, uint32_t block = 256) {
    n60_graph *g = build(rate, p, count, (uint32_t)in.size());
    Lanes out(in.size(), std::vector<float>(in[0].size()));
    if (g) { runInto(g, in, out, 0, in[0].size(), block); n60_graph_retire(g); }
    return out;
}

uint32_t rng = 987654321;
float noise() {
    rng = rng * 1664525u + 1013904223u;
    return (float)((rng >> 8) & 0xFFFF) / 65536.0f - 0.5f;
}
double fromDb(double db) { return std::pow(10.0, db / 20.0); }
double toDb(double x) { return 20.0 * std::log10(std::max(x, 1e-12)); }

// A square wave has a constant |x|, so a peak detector is exact and the gain is out / in per sample.
void fillSquare(std::vector<float> &v, double rate, double hz, double levelDb, size_t from, size_t to) {
    const float a = (float)fromDb(levelDb);
    for (size_t i = from; i < to; ++i) v[i] = std::sin(2.0 * M_PI * hz * (double)i / rate) >= 0 ? a : -a;
}
void fillSine(std::vector<float> &v, double rate, double hz, double levelDb, size_t from, size_t to) {
    const double a = fromDb(levelDb);
    for (size_t i = from; i < to; ++i) v[i] = (float)(a * std::sin(2.0 * M_PI * hz * (double)i / rate));
}

double gainDbAt(const std::vector<float> &out, const std::vector<float> &in, size_t i) {
    return toDb(std::fabs((double)out[i]) / std::fabs((double)in[i]));
}

// Independent model of the upward law (a different algebraic form from core/src/dyn_law.hpp).
double modelBoost(double L, double T, double R, double W, double B, double F) {
    const double s = 1.0 - 1.0 / R, o = L - T;
    double u;
    if (W <= 0) {
        u = s * std::max(0.0, -o);
    } else {
        const double c = std::clamp(W / 2 - o, 0.0, W);
        u = s * (c * c / (2 * W) + std::max(0.0, -o - W / 2));
    }
    return std::max(0.0, std::min(B, u) - std::max(0.0, F - L));
}

uint64_t fnv(const Lanes &l) {
    uint64_t h = 1469598103934665603ull;
    for (const auto &v : l)
        for (float f : v) { uint32_t b; std::memcpy(&b, &f, 4); h = (h ^ b) * 1099511628211ull; }
    return h;
}

// Frozen from the ABI v65 build (before this slice): the 10, 15, 16 and 17-value blocks at 48 kHz and 384 kHz.
struct Frozen { double rate; uint32_t count; uint64_t hash; };
Lanes hashSignal(double rate) {
    const size_t n = (size_t)(0.25 * rate);
    uint32_t save = rng;
    rng = 4242;
    Lanes in(3, std::vector<float>(n));
    for (size_t i = 0; i < n; ++i) {
        in[0][i] = 1.2f * noise();
        in[1][i] = 0.1f * noise() * (i < n / 2 ? 1.0f : 8.0f);
        in[2][i] = 0.6f * noise();
    }
    rng = save;
    return in;
}

void identity(double rate) {
    const size_t n = (size_t)(0.25 * rate);
    for (int linked = 0; linked < 2; ++linked) {
        for (int fb = 0; fb < 2; ++fb) {
            Comp c;
            c.p[17] = 0;
            c.p[0] = -20; c.p[1] = 4; c.p[2] = 3; c.p[7] = 1; c.p[8] = 80;
            c.p[9] = (float)linked; c.p[6] = (float)fb; c.p[12] = (float)(linked ^ fb); c.p[14] = 32;
            c.p[18] = 17; c.p[19] = -45;  // any boost and floor are ignored in mode 0
            const Lanes in = hashSignal(rate);
            const Lanes a = renderOnce(rate, c.p, 17, in), b = renderOnce(rate, c.p, 20, in);
            bool same = true;
            for (size_t l = 0; l < 3; ++l) same = same && std::memcmp(a[l].data(), b[l].data(), n * sizeof(float)) == 0;
            check(same, rate, "20 values with mode 0 equal the 17-value block", linked, fb);
        }
    }
}

// Settled gain of a 1 kHz sine at `levelDb` peak (RMS detector), from the output over the last 100 ms.
double settledSineGain(double rate, const float *p, double levelDb) {
    const size_t n = (size_t)(0.5 * rate), tail = (size_t)(0.1 * rate);
    Lanes in(1, std::vector<float>(n));
    fillSine(in[0], rate, 1000.0, levelDb, 0, n);
    const Lanes out = renderOnce(rate, p, 20, in);
    double si = 0, so = 0;
    for (size_t i = n - tail; i < n; ++i) { si += (double)in[0][i] * in[0][i]; so += (double)out[0][i] * out[0][i]; }
    return 10.0 * std::log10(std::max(so, 1e-30) / std::max(si, 1e-30));
}

void staticLaw(double rate) {
    struct Set { double thr, ratio, knee, boost, floor, makeup; };
    const Set sets[] = {{-40, 3, 8, 12, -70, 0}, {-30, 2, 0, 10, -60, 1.5}};
    for (const Set &st : sets) {
        Comp c;
        c.p[0] = (float)st.thr; c.p[1] = (float)st.ratio; c.p[2] = (float)st.knee; c.p[3] = 5; c.p[4] = 5;
        c.p[5] = (float)st.makeup; c.p[18] = (float)st.boost; c.p[19] = (float)st.floor;
        double worstMeasure = 0, worstModel = 0, maxOut = -1e9;
        for (int db = -90; db <= 0; db += 2) {
            const double L = db - 3.0103;  // RMS of a sine at `db` peak
            const double got = settledSineGain(rate, c.p, db);
            const double meas = n60_measure_dynamics_upward_gain_db(st.thr, st.ratio, st.knee, st.boost, st.floor, st.makeup, L);
            const double model = modelBoost(L, st.thr, st.ratio, st.knee, st.boost, st.floor) + st.makeup;
            worstMeasure = std::max(worstMeasure, std::fabs(got - meas));
            worstModel = std::max(worstModel, std::fabs(meas - model));
            if (st.knee == 0 && L >= st.floor && L <= st.thr) maxOut = std::max(maxOut, L + got - st.makeup);
            if (L <= st.floor - st.boost) check(std::fabs(got - st.makeup) < 0.05, rate, "no lift at or below floor - boost", L, got);
            if (L >= st.thr + st.knee / 2) check(std::fabs(got - st.makeup) < 0.05, rate, "no change above the threshold", L, got);
        }
        check(worstMeasure < 0.1, rate, "settled gain matches the measure function", worstMeasure);
        check(worstModel < 1e-9, rate, "measure function matches the independent model", worstModel);
        if (st.knee == 0) check(maxOut <= st.thr + 0.1, rate, "settled output never above the threshold (hard law)", maxOut);
    }
}

void measureFunction() {
    // C1 at the knee edges and the round trip of the closed-form inverse.
    const double T = -40, R = 3, W = 8, B = 12, F = -90;
    for (double edge : {T - W / 2, T + W / 2}) {
        const double h = 1e-5;
        const double dl = (n60_measure_dynamics_upward_gain_db(T, R, W, B, F, 0, edge) - n60_measure_dynamics_upward_gain_db(T, R, W, B, F, 0, edge - h)) / h;
        const double dr = (n60_measure_dynamics_upward_gain_db(T, R, W, B, F, 0, edge + h) - n60_measure_dynamics_upward_gain_db(T, R, W, B, F, 0, edge)) / h;
        check(std::fabs(dl - dr) < 1e-3, 0, "C1 at the knee edge", dl, dr);
    }
    double worst = 0;
    for (double b = 0.05; b <= B; b += 0.05) {
        double level = 0;
        const int32_t ok = n60_measure_dynamics_input_for_boost(T, R, W, B, F, b, &level);
        check(ok == 1, 0, "input_for_boost has a level", b);
        worst = std::max(worst, std::fabs(n60_measure_dynamics_upward_gain_db(T, R, W, B, F, 0, level) - b));
    }
    check(worst < 1e-9, 0, "input_for_boost round-trips", worst);
    double level = 0;
    check(n60_measure_dynamics_input_for_boost(T, R, W, B, F, B + 1, &level) == 0, 0, "boost beyond the cap has no level");
    check(n60_measure_dynamics_input_for_boost(T, 1.0, W, B, F, 3, &level) == 0, 0, "ratio 1 has no level");
    check(n60_measure_dynamics_input_for_boost(T, R, W, B, -30, 3, &level) == 0, 0, "level below the floor has none");
    check(n60_measure_dynamics_gain_db(N60_MEASURE_DYNAMICS_UPWARD, T, R, W, 0, -200, -50) != n60_measure_dynamics_gain_db(N60_MEASURE_DYNAMICS_UPWARD, T, R, W, 0, -200, -50), 0, "upward kind is NaN in the shared function");
    check(n60_measure_dynamics_upward_gain_db(T, R, W, B, F, 2.5, NAN) == 2.5, 0, "non-finite input returns the make-up");
    // The downward and expander outputs are the old ones (spot values from the v27 formulas).
    check(std::fabs(n60_measure_dynamics_gain_db(N60_MEASURE_DYNAMICS_COMPRESSOR, -20, 4, 0, 0, -1e9, -8) - (-9.0)) < 1e-12, 0, "compressor law unchanged");
    check(std::fabs(n60_measure_dynamics_gain_db(N60_MEASURE_DYNAMICS_EXPANDER, -50, 2, 0, 0, -60, -55) - (-5.0)) < 1e-12, 0, "expander law unchanged");
}

void bounds(double rate) {
    Comp c;
    c.p[3] = 1; c.p[4] = 50; c.p[12] = 0;  // peak detector
    const double levels[] = {-80, -40, -20, -60, -10, -50, -35};
    const size_t seg = (size_t)(0.12 * rate), n = seg * 7;
    Lanes in(1, std::vector<float>(n));
    for (int k = 0; k < 7; ++k) fillSine(in[0], rate, 997.0, levels[k], seg * k, seg * (k + 1));
    const Lanes out = renderOnce(rate, c.p, 20, in);
    double maxGain = -1e9, minGain = 1e9;
    for (size_t i = 0; i < n; ++i) {
        const double a = std::fabs((double)in[0][i]);
        if (a < 0.2 * fromDb(levels[std::min<size_t>(6, i / seg)])) continue;
        const double g = gainDbAt(out[0], in[0], i);
        maxGain = std::max(maxGain, g);
        minGain = std::min(minGain, g);
    }
    check(maxGain <= c.p[18] + 0.05, rate, "lift never above max boost", maxGain);
    check(minGain >= -0.05, rate, "upward never reduces", minGain);
    // Seeded noise bursts: the readback's boostMax stays within the cap.
    n60_graph *g = build(rate, c.p, 20, 1);
    Lanes nz(1, std::vector<float>(seg));
    Lanes o2(1, std::vector<float>(seg));
    for (int k = 0; k < 6; ++k) {
        const float amp = (float)fromDb(k % 2 ? -12 : -45);
        for (auto &x : nz[0]) x = amp * noise();
        runInto(g, nz, o2, 0, seg, 256);
    }
    n60_dynamics_readback rb;
    std::memset(&rb, 0, sizeof rb);
    rb.structSize = sizeof rb;
    check(n60_graph_read_dynamics(g, 5, 0, &rb) == N60_STATUS_OK, rate, "readback");
    check(rb.boostMaxDb <= c.p[18] + 0.05f && rb.boostMaxDb > 1.0f, rate, "boostMax within the cap after bursts", rb.boostMaxDb);
    n60_graph_retire(g);
    // Digital silence stays exactly 0; -90 dBFS noise (below the floor) is not lifted.
    Lanes z(2, std::vector<float>(seg, 0.0f));
    const Lanes zo = renderOnce(rate, c.p, 20, z);
    bool allZero = true;
    for (const auto &v : zo) for (float f : v) allZero = allZero && f == 0.0f;
    check(allZero, rate, "silence stays exactly 0");
    Lanes q(1, std::vector<float>(seg * 2));
    for (auto &x : q[0]) x = (float)fromDb(-90) * noise() * 3.4641f;  // about -90 dBFS RMS
    const Lanes qo = renderOnce(rate, c.p, 20, q);
    double si = 0, so = 0;
    for (size_t i = seg; i < seg * 2; ++i) { si += (double)q[0][i] * q[0][i]; so += (double)qo[0][i] * qo[0][i]; }
    check(std::fabs(10 * std::log10(so / si)) < 0.05, rate, "-90 dBFS noise is not lifted", 10 * std::log10(so / si));
}

void onsets(double rate) {
    {
        Comp c;
        c.p[3] = 1; c.p[4] = 20; c.p[12] = 0;
        const size_t S = (size_t)(0.1 * rate), n = (size_t)(0.2 * rate);
        Lanes in(1, std::vector<float>(n));
        fillSquare(in[0], rate, 1000.0, -50, 0, S);
        fillSquare(in[0], rate, 1000.0, -6, S, n);
        const Lanes out = renderOnce(rate, c.p, 20, in);
        const double lifted = gainDbAt(out[0], in[0], S - 1);
        check(std::fabs(lifted - 10.0) < 0.1, rate, "quiet passage lifted by the law", lifted);
        const double after = gainDbAt(out[0], in[0], S + (size_t)std::lround(0.005 * rate));
        check(std::fabs(after) < 0.5, rate, "step settles within 0.5 dB by 5 ms", after);
    }
    {
        Comp c;
        c.p[3] = 0.3f; c.p[4] = 200; c.p[12] = 0;
        const uint32_t L = (uint32_t)std::lround(0.002 * rate);
        c.p[14] = (float)L;
        const size_t S = (size_t)(0.1 * rate), n = (size_t)(0.2 * rate);
        Lanes in(1, std::vector<float>(n));
        fillSquare(in[0], rate, 1000.0, -50, 0, S);
        fillSquare(in[0], rate, 1000.0, -6, S, n);
        const Lanes out = renderOnce(rate, c.p, 20, in);
        double pre = 0, post = 0;
        for (size_t i = 0; i < S + L; ++i) pre = std::max(pre, (double)std::fabs(out[0][i]));
        for (size_t i = S + L; i < n; ++i) post = std::max(post, (double)std::fabs(out[0][i]));
        check(post <= fromDb(-6 + 0.5), rate, "lookahead: no output above the delayed input peak + 0.5 dB", toDb(post));
        check(pre <= fromDb(-50 + 10 + 0.5), rate, "lookahead: the quiet part keeps its lift", toDb(pre));
    }
}

void mixChecks(double rate) {
    const size_t n = (size_t)(0.3 * rate);
    Lanes in(2, std::vector<float>(n));
    for (size_t i = 0; i < n; ++i) { in[0][i] = 0.01f * noise(); in[1][i] = 0.02f * noise(); }
    Comp c;
    const Lanes full = renderOnce(rate, c.p, 20, in);
    c.p[10] = 0;
    const Lanes dry = renderOnce(rate, c.p, 20, in);
    c.p[10] = 50;
    const Lanes half = renderOnce(rate, c.p, 20, in);
    double worstDry = 0, worstHalf = 0;
    for (size_t l = 0; l < 2; ++l) {
        for (size_t i = 0; i < n; ++i) {
            worstDry = std::max(worstDry, (double)std::fabs(dry[l][i] - in[l][i]));
            worstHalf = std::max(worstHalf, (double)std::fabs(half[l][i] - 0.5f * (in[l][i] + full[l][i])));
        }
    }
    check(worstDry == 0.0, rate, "upward mix 0 is the dry signal", worstDry);
    check(worstHalf < 1e-6, rate, "upward mix 50 is the mean of dry and wet", worstHalf);
}

double maxGainStep(const Lanes &out, const Lanes &in, size_t from, size_t to, float minAbs) {
    double worst = 0, prev = 0;
    bool have = false;
    for (size_t i = from; i < to; ++i) {
        if (std::fabs(in[0][i]) < minAbs) continue;
        const double g = gainDbAt(out[0], in[0], i);
        if (have) worst = std::max(worst, std::fabs(g - prev));
        prev = g;
        have = true;
    }
    return worst;
}

void liveEdits(double rate) {
    Comp c;
    c.p[3] = 50; c.p[4] = 50;
    const size_t n = (size_t)(1.0 * rate);
    Lanes in(1, std::vector<float>(n));
    float lp = 0;
    for (auto &x : in[0]) { lp = 0.9f * lp + 0.1f * noise(); x = 0.35f * lp * 8.0f; }  // coloured noise, about -34 dBFS RMS
    n60_graph *g = build(rate, c.p, 20, 1);
    Lanes out(1, std::vector<float>(n));
    const size_t step = n / 5;
    const n60_param_record edits[4][1] = {{{5, 17, 0.0f, 0}}, {{5, 17, 1.0f, 0}}, {{5, 18, 20.0f, 0}}, {{5, 19, -80.0f, 0}}};
    for (int k = 0; k < 5; ++k) {
        if (k > 0) check(n60_graph_post_params(g, edits[k - 1], 1) == N60_STATUS_OK, rate, "mode, boost and floor are live", k);
        runInto(g, in, out, step * k, step * (k + 1), 128);
    }
    n60_graph_retire(g);
    const double worst = maxGainStep(out, in, (size_t)(0.1 * rate), n, 0.02f);
    check(worst < 0.05, rate, "no sample-to-sample gain step above 0.05 dB over live edits", worst);
    // The same posts change the gain (the mode edit is audible).
    n60_graph *g2 = build(rate, c.p, 20, 1);
    Lanes sq(1, std::vector<float>(n));
    fillSquare(sq[0], rate, 1000.0, -50, 0, n);
    Lanes o2(1, std::vector<float>(n));
    runInto(g2, sq, o2, 0, n / 2, 256);
    const double gUp = gainDbAt(o2[0], sq[0], n / 2 - 1);
    const n60_param_record down = {5, 17, 0.0f, 0};
    n60_graph_post_params(g2, &down, 1);
    runInto(g2, sq, o2, n / 2, n, 256);
    const double gDown = gainDbAt(o2[0], sq[0], n - 1);
    n60_graph_retire(g2);
    check(gUp > 9.0 && std::fabs(gDown) < 0.1, rate, "a live mode switch glides from lifted to unity", gUp, gDown);
    // Topology 1 with mode 1 is the same as topology 0 with mode 1 (upward is always feed-forward).
    Comp t1 = c;
    t1.p[6] = 1;
    const Lanes a = renderOnce(rate, c.p, 20, in), b = renderOnce(rate, t1.p, 20, in);
    check(std::memcmp(a[0].data(), b[0].data(), n * sizeof(float)) == 0, rate, "topology is ignored in upward mode");
}

// Time (seconds) for the lift to reach 90% of its settled value after a drop from loud to a quieter passage.
double riseTime(double rate, double quietDb, bool pdr) {
    Comp c;
    c.p[3] = 1; c.p[4] = 100; c.p[7] = pdr ? 1.0f : 0.0f; c.p[12] = 0;
    const size_t S = (size_t)(0.1 * rate), n = (size_t)(1.5 * rate);
    Lanes in(1, std::vector<float>(n));
    fillSquare(in[0], rate, 1000.0, -10, 0, S);
    fillSquare(in[0], rate, 1000.0, quietDb, S, n);
    const Lanes out = renderOnce(rate, c.p, 20, in);
    const double final = gainDbAt(out[0], in[0], n - 1);
    for (size_t i = S; i < n; ++i)
        if (gainDbAt(out[0], in[0], i) >= 0.9 * final) return (double)(i - S) / rate;
    return 99.0;
}

void releaseAndGroups(double rate) {
    const double smallPdr = riseTime(rate, -33, true), bigPdr = riseTime(rate, -50, true);
    check(smallPdr < bigPdr, rate, "program-dependent release lengthens with lift depth", smallPdr, bigPdr);
    // A linked 3-lane group with lane 3 excluded (the LFE): all lanes take the lift of the others.
    Comp c;
    c.p[3] = 1; c.p[4] = 100; c.p[9] = 1; c.p[12] = 0; c.p[16] = 3;
    const size_t n = (size_t)(0.4 * rate);
    Lanes in(3, std::vector<float>(n));
    fillSquare(in[0], rate, 1000.0, -50, 0, n);
    fillSquare(in[1], rate, 1000.0, -52, 0, n);
    fillSquare(in[2], rate, 1000.0, -8, 0, n);
    const Lanes out = renderOnce(rate, c.p, 20, in);
    const double g0 = gainDbAt(out[0], in[0], n - 1), g2 = gainDbAt(out[2], in[2], n - 1);
    check(g0 > 8.0 && std::fabs(g0 - g2) < 0.01, rate, "the excluded lane takes the group's lift", g0, g2);
    c.p[16] = 0;
    const Lanes out2 = renderOnce(rate, c.p, 20, in);
    check(std::fabs(gainDbAt(out2[0], in[0], n - 1)) < 0.5, rate, "without the exclusion the loud lane holds the group down");
}

double thdn(const std::vector<float> &x, double rate, double hz, size_t from, size_t to) {
    // Whole cycles only; project on sin and cos at hz.
    const size_t cycles = (size_t)((double)(to - from) * hz / rate);
    const size_t len = (size_t)std::llround((double)cycles * rate / hz);
    double sc = 0, ss = 0, tot = 0;
    for (size_t i = 0; i < len; ++i) {
        const double ph = 2.0 * M_PI * hz * (double)i / rate;
        const double v = x[from + i];
        sc += v * std::cos(ph);
        ss += v * std::sin(ph);
        tot += v * v;
    }
    const double a = 2.0 * sc / (double)len, b = 2.0 * ss / (double)len;
    const double fund = 0.5 * (a * a + b * b) * (double)len;
    return 10.0 * std::log10(std::max(tot - fund, 1e-30) / fund);
}

void distortion(double rate) {
    struct Case { double hz; float window; double limit; };
    for (const Case &k : {Case{1000.0, 20.0f, -70.0}, Case{40.0, 50.0f, -60.0}}) {
        Comp c;
        c.p[3] = 100; c.p[4] = 100; c.p[13] = k.window;
        const size_t n = (size_t)(2.0 * rate);
        Lanes in(1, std::vector<float>(n));
        fillSine(in[0], rate, k.hz, -40, 0, n);
        const Lanes out = renderOnce(rate, c.p, 20, in);
        const double d = thdn(out[0], rate, k.hz, (size_t)(1.0 * rate), n);
        check(d < k.limit, rate, "THD+N of a lifted sine", k.hz, d);
    }
}

void readbackAndRates(double rate) {
    Comp c;
    c.p[3] = 1; c.p[4] = 100; c.p[12] = 0; c.p[18] = 12;
    const size_t n = (size_t)(0.5 * rate);
    Lanes in(2, std::vector<float>(n));
    fillSquare(in[0], rate, 1000.0, -50, 0, n);
    fillSquare(in[1], rate, 1000.0, -50, 0, n);
    n60_graph *g = build(rate, c.p, 20, 2);
    Lanes out(2, std::vector<float>(n));
    runInto(g, in, out, 0, n, 256);
    n60_dynamics_readback rb;
    std::memset(&rb, 0, sizeof rb);
    rb.structSize = sizeof rb;
    check(n60_graph_read_dynamics(g, 5, 0, &rb) == N60_STATUS_OK, rate, "readback status");
    const double model = modelBoost(-50, -30, 2, 6, 12, -60);
    check(std::fabs(rb.boostNowDb - model) < 0.1 && std::fabs(rb.boostMaxDb - model) < 0.1, rate, "boostNow and boostMax match the model", rb.boostNowDb, model);
    check(rb.grNowDb == 0.0f && rb.grMaxDb == 0.0f && rb.kind == N60_STAGE_COMPRESSOR, rate, "reduction reads 0 in upward mode");
    n60_dynamics_readback old;
    std::memset(&old, 0, sizeof old);
    old.structSize = (uint32_t)offsetof(n60_dynamics_readback, boostNowDb);
    old.boostNowDb = 123.0f;
    check(n60_graph_read_dynamics(g, 5, 0, &old) == N60_STATUS_OK && old.boostNowDb == 123.0f && old.kind == N60_STAGE_COMPRESSOR &&
              old.structSize == offsetof(n60_dynamics_readback, boostNowDb), rate, "an old-size struct reads as before");
    n60_dynamics_readback bad = old;
    bad.structSize = 20;
    check(n60_graph_read_dynamics(g, 5, 0, &bad) == N60_STATUS_ABI_MISMATCH, rate, "another struct size is refused");
    // boostMax is reset by the read.
    check(n60_graph_read_dynamics(g, 5, 0, &rb) == N60_STATUS_OK && rb.boostMaxDb == 0.0f, rate, "boostMax is reset by the read", rb.boostMaxDb);
    n60_graph_retire(g);
    // Downward mode of the same block reads no boost.
    c.p[17] = 0;
    c.p[0] = -60;
    n60_graph *gd = build(rate, c.p, 20, 2);
    Lanes ld(2, std::vector<float>(n));
    fillSquare(ld[0], rate, 1000.0, -20, 0, n);
    fillSquare(ld[1], rate, 1000.0, -20, 0, n);
    runInto(gd, ld, out, 0, n, 256);
    std::memset(&rb, 0, sizeof rb);
    rb.structSize = sizeof rb;
    n60_graph_read_dynamics(gd, 5, 0, &rb);
    check(rb.boostNowDb == 0.0f && rb.boostMaxDb == 0.0f && rb.grNowDb > 5.0f, rate, "downward reads reduction and no boost", rb.grNowDb);
    n60_graph_retire(gd);
}

// Lift trajectory of one analogue-time signal on a 1 ms grid.
std::vector<double> trajectory(double rate) {
    Comp c;
    c.p[3] = 2; c.p[4] = 20; c.p[12] = 0;
    const size_t n = (size_t)(0.4 * rate);
    Lanes in(1, std::vector<float>(n));
    const auto at = [&](double t) { return (size_t)std::llround(t * rate); };
    fillSquare(in[0], rate, 1000.0, -50, 0, at(0.1));
    fillSquare(in[0], rate, 1000.0, -10, at(0.1), at(0.2));
    fillSquare(in[0], rate, 1000.0, -50, at(0.2), n);
    const Lanes out = renderOnce(rate, c.p, 20, in);
    std::vector<double> t;
    for (int ms = 1; ms < 399; ++ms) t.push_back(gainDbAt(out[0], in[0], at(ms * 0.001)));
    return t;
}

void rates() {
    const std::vector<double> ref = trajectory(384000.0);
    for (double r : {44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0}) {
        const std::vector<double> t = trajectory(r);
        double worst = 0;
        for (size_t i = 0; i < t.size(); ++i) worst = std::max(worst, std::fabs(t[i] - ref[i]));
        check(worst < 0.2, r, "lift trajectory agrees across rates", worst);
    }
}

void determinismAndCarry(double rate) {
    Comp c;
    c.p[3] = 5; c.p[4] = 50; c.p[14] = 16;
    const size_t n = (size_t)(0.5 * rate);
    Lanes in(2, std::vector<float>(n));
    for (size_t i = 0; i < n; ++i) { in[0][i] = 0.01f * noise(); in[1][i] = 0.02f * noise(); }
    const Lanes a = renderOnce(rate, c.p, 20, in, 256), b = renderOnce(rate, c.p, 20, in, 256), d = renderOnce(rate, c.p, 20, in, 77);
    check(fnv(a) == fnv(b), rate, "bit-identical reruns (a fresh stage is the reset state)");
    check(fnv(a) == fnv(d), rate, "block size does not change the result");
    // A rebuild starts the stage from 0 dB lift (the compressor keeps no state across a rebuild; the rebuild fade hides
    // it, as in downward mode): after the fade the lift climbs back to the law's value.
    Comp q;
    q.p[3] = 5; q.p[4] = 20;
    q.p[12] = 0;
    const size_t m = (size_t)(0.6 * rate);
    Lanes sq(1, std::vector<float>(m));
    fillSquare(sq[0], rate, 1000.0, -50, 0, m);
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = N60_STAGE_COMPRESSOR;
    s.stageId = 5;
    s.laneA = N60_LANE_ALL;
    s.params = q.p;
    s.paramCount = 20;
    n60_graph_desc dd;
    std::memset(&dd, 0, sizeof dd);
    dd.structSize = sizeof dd;
    dd.abiVersion = N60_GRAPH_ABI_VERSION;
    dd.sampleRate = rate;
    dd.maxBlockFrames = 4096;
    dd.inputChannels = dd.outputChannels = 1;
    dd.stages = &s;
    dd.stageCount = 1;
    n60_graph *g = nullptr;
    if (n60_graph_build(&dd, &g) != N60_STATUS_OK) { check(false, rate, "build"); return; }
    Lanes out(1, std::vector<float>(m));
    runInto(g, sq, out, 0, m / 3, 256);
    q.p[14] = 8;  // a lookahead change is topology, so this publishes a rebuilt stage
    check(n60_graph_publish(g, &dd) == N60_STATUS_OK, rate, "publish");
    runInto(g, sq, out, m / 3, m, 256);
    n60_graph_retire(g);
    const double end = gainDbAt(out[0], sq[0], m - 1);
    check(std::fabs(end - 10.0) < 0.1, rate, "the lift is back at the law's value after a rebuild", end);
}

void validation(double rate) {
    n60_status st;
    Comp c;
    check(build(rate, c.p, 20, 2, &st) != nullptr, rate, "20-value block builds");
    for (int i : {17, 18, 19}) {
        Comp bad;
        bad.p[i] = i == 17 ? 2.0f : i == 18 ? 25.0f : -20.0f;
        check(build(rate, bad.p, 20, 2, &st) == nullptr && st == N60_STATUS_BAD_ARGUMENT, rate, "out-of-range mode, boost or floor refused", i);
    }
    Comp frac;
    frac.p[17] = 0.5f;
    check(build(rate, frac.p, 20, 2, &st) == nullptr && st == N60_STATUS_BAD_ARGUMENT, rate, "a fractional mode is refused");
    check(build(rate, c.p, 18, 2, &st) == nullptr && st == N60_STATUS_BAD_ARGUMENT, rate, "an 18-value block is refused");
    n60_graph *g = build(rate, c.p, 20, 2);
    if (g) {
        n60_param_record ok[3] = {{5, 17, 0.0f, 0}, {5, 18, 24.0f, 0}, {5, 19, -30.0f, 0}};
        check(n60_graph_post_params(g, ok, 3) == N60_STATUS_OK, rate, "[17]..[19] are live");
        n60_graph_retire(g);
    }
}
}  // namespace

int main(int argc, char **argv) {
    const double ratesList[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    if (argc > 1 && std::strcmp(argv[1], "--hash") == 0) {
        // Prints the output hashes used for the frozen values (run against an ABI v65 build to refresh them).
        for (double r : {48000.0, 384000.0})
            for (uint32_t cnt : {10u, 15u, 16u, 17u}) {
                Comp c;
                c.p[0] = -20; c.p[1] = 4; c.p[2] = 3; c.p[7] = 1; c.p[8] = 80; c.p[9] = 1; c.p[12] = 1; c.p[14] = cnt >= 15 ? 32.0f : 0.0f;
                c.p[17] = 0;
                std::printf("{%.0f, %u, 0x%llxull},\n", r, cnt, (unsigned long long)fnv(renderOnce(r, c.p, cnt, hashSignal(r))));
            }
        return 0;
    }
    static const Frozen frozen[] = {
#include "comp_upward_frozen.inc"
    };
#if defined(__APPLE__)
    // The hashes are bit patterns from the Apple build; another libm or FMA contraction (Linux CI) changes the last bit of
    // the same maths, so there the identity check (20 values equal 17 values bit for bit) stands in.
    for (const Frozen &f : frozen) {
        Comp c;
        c.p[0] = -20; c.p[1] = 4; c.p[2] = 3; c.p[7] = 1; c.p[8] = 80; c.p[9] = 1; c.p[12] = 1; c.p[14] = f.count >= 15 ? 32.0f : 0.0f;
        c.p[17] = 0;
        check(fnv(renderOnce(f.rate, c.p, f.count, hashSignal(f.rate))) == f.hash, f.rate, "frozen v65 output hash", f.count);
    }
#else
    (void)frozen;
#endif
    measureFunction();
    rates();
    for (double rate : ratesList) {
        identity(rate);
        staticLaw(rate);
        bounds(rate);
        onsets(rate);
        mixChecks(rate);
        liveEdits(rate);
        releaseAndGroups(rate);
        distortion(rate);
        readbackAndRates(rate);
        determinismAndCarry(rate);
        validation(rate);
    }
    if (failures == 0) std::printf("comp upward: ok\n");
    return failures == 0 ? 0 : 1;
}
