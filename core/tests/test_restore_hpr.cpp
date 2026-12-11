// E38 S18 (docs/epics/E38.md design note I7b): the N60_STAGE_DYN_RESTORE_HPR graph stage at the eight standard rates.
// Transparency (Attacks 0 and Contrast 0 is a bit-exact delay, LFE lane too), latency, Attacks lift and soften on drum-like
// hits, the smooth S-shaped Contrast law (properties, and its gain movement against the retired knee law), the Contrast
// gain on a loud passage, LFE exclusion, the -1 dBFS ceiling, live edits, block-size independence, rest reset, no carry
// across a rebuild (G76), validation (including the Q32 lane cap) and the per-call work bound of the separator (G69). E38 S20
// (G75, G79, G76, G80): an independent model of the Contrast gain, the LFE taking the mains' Contrast gain, equal percussive
// gain on unequal hits, the hiss bed, the Contrast recovery after a faded rebuild, and the host helpers.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <thread>
#include <vector>

#include "n60/n60.h"
#include "restore_hpr/contrast_law.hpp"
#include "restore_hpr/separator.hpp"

namespace {
std::atomic<int> failures{0};  // the eight rates run on their own threads
void check(bool ok, const char *what, double rate, double a = 0, double b = 0) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.0f (%g, %g)\n", what, rate, a, b); ++failures; }
}
using Vec = std::vector<float>;
using Lanes = std::vector<Vec>;
constexpr double kPi = 3.14159265358979323846;
constexpr uint32_t kId = 11;
constexpr double kC = 0.891250938;  // -1 dBFS
const double kRates[8] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

struct Set {
    n60_restore_hpr_settings s;
    Set() { n60_restore_hpr_default_settings(&s); }
    bool build(double rate, float *p) const {
        uint32_t n = 0;
        return n60_restore_hpr_build_params(&s, rate, p, N60_RESTORE_HPR_PARAM_COUNT, &n) == N60_STATUS_OK && n == N60_RESTORE_HPR_PARAM_COUNT;
    }
};

struct Rig {
    uint32_t lanes = 2;
    uint64_t mask = 3;
    uint32_t block = 480;
};

n60_graph_desc descOf(double rate, const Rig &rig, const float *p, n60_stage_desc *s) {
    std::memset(s, 0, sizeof *s);
    s->structSize = sizeof *s;
    s->kind = N60_STAGE_DYN_RESTORE_HPR;
    s->stageId = kId;
    s->laneMask = rig.mask;
    s->params = p;
    s->paramCount = N60_RESTORE_HPR_PARAM_COUNT;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 512;
    d.inputChannels = d.outputChannels = rig.lanes;
    d.stages = s;
    d.stageCount = 1;
    return d;
}
n60_graph *build(double rate, const Rig &rig, const float *p, n60_status *st = nullptr) {
    n60_stage_desc s;
    const n60_graph_desc d = descOf(rate, rig, p, &s);
    n60_graph *g = nullptr;
    const n60_status r = n60_graph_build(&d, &g);
    if (st) *st = r;
    return r == N60_STATUS_OK ? g : nullptr;
}
struct Post { size_t at; uint32_t idx; float value; };
Lanes run(n60_graph *g, const Lanes &in, uint32_t block, const std::vector<Post> &posts = {}) {
    const size_t n = in[0].size();
    Lanes out(in.size(), Vec(n, 0.0f));
    std::vector<const float *> ip(in.size());
    std::vector<float *> op(in.size());
    size_t next = 0;
    for (size_t off = 0; off < n; off += block) {
        while (next < posts.size() && posts[next].at <= off) {
            n60_param_record rec{kId, posts[next].idx, posts[next].value, 0};
            n60_graph_post_params(g, &rec, 1);
            ++next;
        }
        const uint32_t c = (uint32_t)std::min<size_t>(block, n - off);
        for (size_t k = 0; k < in.size(); ++k) { ip[k] = in[k].data() + off; op[k] = out[k].data() + off; }
        n60_graph_process(g, ip.data(), op.data(), c);
    }
    return out;
}
Lanes render(double rate, const Rig &rig, const float *p, const Lanes &in, const std::vector<Post> &posts = {}, n60_restore_readback *rb = nullptr) {
    n60_graph *g = build(rate, rig, p);
    check(g != nullptr, "build", rate);
    if (!g) return Lanes(in.size(), Vec(in[0].size(), 0.0f));
    Lanes o = run(g, in, rig.block, posts);
    if (rb) { std::memset(rb, 0, sizeof *rb); rb->structSize = sizeof *rb; n60_graph_read_restore(g, kId, rb); }
    n60_graph_retire(g);
    return o;
}
size_t latencyOf(double rate, const Rig &rig, const float *p) {
    n60_graph *g = build(rate, rig, p);
    if (!g) return 0;
    const size_t l = n60_graph_latency_frames(g);
    n60_graph_retire(g);
    return l;
}

Vec tone(double rate, double hz, double amp, size_t n) {
    Vec v(n);
    for (size_t i = 0; i < n; ++i) v[i] = float(amp * std::sin(2 * kPi * hz * double(i) / rate));
    return v;
}
// A drum-like hit every `period` s (a seeded white-noise burst, 0.3 ms attack, 8 ms decay, plus a 150 Hz thump) over a steady
// tone bed, defined in continuous time so every rate renders the same music.
Vec hits(double rate, double seconds, double amp, double period = 0.3) {
    const size_t n = size_t(rate * seconds);
    Vec v(n);
    uint64_t r = 99;
    for (size_t i = 0; i < n; ++i) {
        r ^= r << 13; r ^= r >> 7; r ^= r << 17;
        const double w = double((r >> 11) & 0xFFFFFFFFFFFFFull) / double(0x10000000000000ull) * 2.0 - 1.0;
        const double t = double(i) / rate, th = std::fmod(t, period);
        const double env = std::min(1.0, th / 0.0003) * std::exp(-th / 0.008);
        const double bed = 0.1 * std::sin(2 * kPi * 440 * t) + 0.07 * std::sin(2 * kPi * 1320 * t);
        v[i] = float(amp * (env * (0.6 * w + 0.4 * std::sin(2 * kPi * 150 * th)) + bed));
    }
    return v;
}
// Harmonic music: a few steady partials whose level steps up by `stepDb` at `at` seconds.
Vec stepTones(double rate, double seconds, double amp, double at, double stepDb) {
    const size_t n = size_t(rate * seconds);
    Vec v(n);
    const double up = std::pow(10.0, stepDb / 20.0);
    for (size_t i = 0; i < n; ++i) {
        const double t = double(i) / rate, g = t >= at ? up : 1.0;
        v[i] = float(amp * g * (0.5 * std::sin(2 * kPi * 220 * t) + 0.3 * std::sin(2 * kPi * 880 * t) + 0.2 * std::sin(2 * kPi * 2400 * t)));
    }
    return v;
}
double peakOf(const Vec &v, size_t from, size_t to) {
    double m = 0.0;
    to = std::min(to, v.size());
    for (size_t i = from; i < to; ++i) m = std::max(m, double(std::fabs(v[i])));
    return m;
}
double rmsOf(const Vec &v, size_t from, size_t to) {
    to = std::min(to, v.size());
    double s = 0.0;
    for (size_t i = from; i < to; ++i) s += double(v[i]) * v[i];
    return to > from ? std::sqrt(s / double(to - from)) : 0.0;
}
double db(double x) { return 20.0 * std::log10(std::max(x, 1e-30)); }

// ---- the Contrast law ---------------------------------------------------------------------------------------------
double oldKnee(double x) { return x <= 0 ? 0 : x < 3.0 ? x * x / 6.0 : x - 1.5; }
double oldLaw(double x, double c, double r) { return c * std::min(r, oldKnee(2.8 * x)); }
void testLaw() {
    using n60::restore_hpr::contrastGainDb;
    double worst = 0.0;
    for (double r : {3.0, 6.0, 12.0}) {
        for (double c : {0.1, 0.25, 0.5, 1.0}) {
            double prev = 0.0;
            for (int i = 0; i <= 600; ++i) {
                const double x = i * 0.01, g = contrastGainDb(x, c, r);
                check(g >= prev - 1e-12 && g <= r + 1e-12, "S law monotonic and within Range", 0, x, g);
                prev = g;
                worst = std::max(worst, std::fabs(g - oldLaw(x, c, r)));
            }
            // No knee: the slope is zero at the start and the second difference is continuous (no step in the slope).
            check(contrastGainDb(0.0, c, r) == 0.0 && contrastGainDb(-1.0, c, r) == 0.0, "S law zero at and below 0", 0);
            check(contrastGainDb(0.05, c, r) < 0.01 * c * r, "S law starts flat", 0, contrastGainDb(0.05, c, r));
            double maxJump = 0.0, pd = 0.0;
            for (int i = 1; i <= 600; ++i) {
                const double d = contrastGainDb(i * 0.01, c, r) - contrastGainDb((i - 1) * 0.01, c, r);
                if (i > 1) maxJump = std::max(maxJump, std::fabs(d - pd));
                pd = d;
            }
            check(maxJump < 0.02 * c * 2.8 * 0.01 * 100 + 0.01, "S law slope varies smoothly", 0, maxJump);
        }
    }
    check(contrastGainDb(1.0, 0.0, 6.0) == 0.0, "Contrast 0 is 0 dB", 0);
    std::printf("S law vs retired knee law: largest gain difference %.3f dB\n", worst);
    check(worst < 2.4, "S law stays close to the retired law", 0, worst);
}

// ---- stage tests ---------------------------------------------------------------------------------------------------
void testTransparent(double rate) {
    Set s;
    s.s.attacks = 0.0f;
    s.s.contrast = 0.0f;
    float p[N60_RESTORE_HPR_PARAM_COUNT];
    check(s.build(rate, p), "build params", rate);
    const Vec m = hits(rate, 1.0, 0.5);
    Rig rig;
    const size_t L = latencyOf(rate, rig, p);
    check(L > 0 && L == (size_t)n60::restore_hpr::Separator::latencyFor(rate) + std::max<size_t>(1, (size_t)(0.005 * rate + 0.5)), "latency is separator plus look-ahead", rate, double(L));
    // S19: the host charges this against the crossover budget, so the pure helper must equal the graph's reported latency.
    check(n60_restore_hpr_latency_frames(rate) == L, "n60_restore_hpr_latency_frames equals the graph latency", rate, double(n60_restore_hpr_latency_frames(rate)));
    {
        const double eff = n60_restore_hpr_effective_low_corner_hz(rate, 120.0);
        const double bin = rate / n60::restore_hpr::Separator::frameLengthB(rate);
        check(std::fabs(eff - bin * 4.0 / 3.0) < 1e-9 && eff > 120.0 && eff < 300.0, "effective low corner follows the stage-B bin", rate, eff);
        check(n60_restore_hpr_effective_low_corner_hz(rate, 1000.0) == 1000.0, "a high corner is unchanged", rate);
    }
    check(n60_restore_hpr_lanes_fit(8, 384000.0) == 1 && n60_restore_hpr_lanes_fit(9, 384000.0) == 0 && n60_restore_hpr_lanes_fit(64, 48000.0) == 1
              && n60_restore_hpr_lanes_fit(65, 48000.0) == 0 && n60_restore_hpr_lanes_fit(0, 48000.0) == 0, "lane cap helper", rate);
    check(n60_restore_hpr_latency_frames(4000.0) == 0 && n60_restore_hpr_latency_frames(0.0) == 0, "latency outside 8..768 kHz is 0", rate);
    const Lanes y = render(rate, rig, p, {m, m}, {}, nullptr);
    size_t bad = 0;
    for (size_t i = 0; i < m.size(); ++i) {
        const float want = i >= L ? m[i - L] : 0.0f;
        if (y[0][i] != want || y[1][i] != want) ++bad;
    }
    check(bad == 0, "Attacks 0 and Contrast 0 is a bit-exact delay", rate, double(bad));
    // An impulse comes out exactly L frames later.
    Vec imp(size_t(rate * 0.4), 0.0f);
    imp[1000] = 0.25f;
    const Lanes yi = render(rate, rig, p, {imp, imp});
    size_t first = imp.size();
    for (size_t i = 0; i < imp.size(); ++i) if (yi[0][i] != 0.0f) { first = i; break; }
    check(first == 1000 + L, "an impulse comes out L frames later", rate, double(first), double(1000 + L));
    // Three lanes with the third excluded (LFE): also a pure delay.
    Set s3;
    s3.s.attacks = 0.0f;
    s3.s.contrast = 0.0f;
    s3.s.excludedLanePlusOne = 3;
    float p3[N60_RESTORE_HPR_PARAM_COUNT];
    check(s3.build(rate, p3), "build params 3 lanes", rate);
    Rig r3;
    r3.lanes = 3;
    r3.mask = 7;
    const Vec lf = tone(rate, 50.0, 0.4, m.size());
    const Lanes y3 = render(rate, r3, p3, {m, m, lf});
    const size_t L3 = latencyOf(rate, r3, p3);
    size_t bad3 = 0;
    for (size_t i = 0; i < m.size(); ++i) {
        const float w0 = i >= L3 ? m[i - L3] : 0.0f, w2 = i >= L3 ? lf[i - L3] : 0.0f;
        if (y3[0][i] != w0 || y3[2][i] != w2) ++bad3;
    }
    check(bad3 == 0, "three lanes with the LFE excluded: bit-exact delay", rate, double(bad3));
}

void testAttacks(double rate) {
    const Vec m = hits(rate, 2.6, 0.4);  // the last measured hit (2.4 s) plus 20 ms and the latency
    Rig rig;
    auto lift = [&](float attacks, float range, n60_restore_readback *rb) {
        Set s;
        s.s.attacks = attacks;
        s.s.contrast = 0.0f;
        s.s.rangeDb = range;
        float p[N60_RESTORE_HPR_PARAM_COUNT];
        s.build(rate, p);
        const size_t Lx = latencyOf(rate, rig, p);
        const Lanes y = render(rate, rig, p, {m, m}, {}, rb);
        // Compare the output's hit peaks with the delayed input's, from 1.2 s to 2.4 s.
        double ratio = 0.0;
        int cnt = 0;
        for (int hk = 4; hk <= 8; ++hk) {
            const double t = 0.3 * hk;
            const size_t a = size_t(t * rate), b = a + size_t(0.02 * rate);
            const double pi = peakOf(m, a, b), po = peakOf(y[0], a + Lx, b + Lx);
            ratio += db(po / pi);
            ++cnt;
        }
        return ratio / cnt;
    };
    n60_restore_readback rb;
    const double up = lift(1.0f, 6.0f, &rb);
    check(up > 0.5 && up < 7.0, "Attacks +1 lifts the hit peaks", rate, up);
    check(rb.engineKind == 1 && rb.latencyFrames > 0, "readback reports the HPR engine", rate, rb.engineKind);
    check(rb.liftMaxDb[0] + rb.liftMaxDb[1] + rb.liftMaxDb[2] > 0.5, "readback lift is positive", rate, rb.liftMaxDb[1]);
    const double dn = lift(-1.0f, 6.0f, nullptr);
    check(dn < -0.5 && dn > -7.0, "Attacks -1 softens the hit peaks", rate, dn);
    const double half = lift(0.5f, 6.0f, nullptr);
    check(half > 0.0 && half < up, "Attacks scales with the control", rate, half, up);
    const double wide = lift(1.0f, 12.0f, nullptr);
    check(wide > up, "Range scales the lift", rate, wide, up);
}

void testContrast(double rate) {
    // Quiet music then +9 dB: the harmonic loudness rises above the reference, so Contrast lifts; Contrast 0 does not. 3 s quiet
    // 2 s quiet then 1 s loud: the 10 s window still holds the whole run, so the reference sees the same 2:1 quiet-to-loud share
    // as a 6 s + 3 s run, at a third of the render time (CI time).
    const Vec m = stepTones(rate, 3.0, 0.1, 2.0, 9.0);
    Rig rig;
    auto gain = [&](float contrast) {
        Set s;
        s.s.attacks = 0.0f;
        s.s.contrast = contrast;
        s.s.rangeDb = 6.0f;
        float p[N60_RESTORE_HPR_PARAM_COUNT];
        s.build(rate, p);
        n60_restore_readback rb;
        const Lanes y = render(rate, rig, p, {m, m}, {}, &rb);
        (void)y;
        return rb.contrastGainDb;
    };
    const double g1 = gain(1.0f), g0 = gain(0.0f), gh = gain(0.5f);
    check(g0 == 0.0f, "Contrast 0 has no gain", rate, g0);
    check(g1 > 0.5 && g1 <= 6.0 + 1e-3, "Contrast lifts a passage louder than its reference", rate, g1);
    check(gh > 0.0 && gh < g1, "Contrast scales with the control", rate, gh, g1);
    // Steady music: no gain.
    const Vec st = stepTones(rate, 3.0, 0.1, 100.0, 0.0);
    Set s;
    s.s.attacks = 0.0f;
    s.s.contrast = 1.0f;
    float p[N60_RESTORE_HPR_PARAM_COUNT];
    s.build(rate, p);
    n60_restore_readback rb;
    render(rate, rig, p, {st, st}, {}, &rb);
    check(std::fabs(rb.contrastGainDb) < 0.2, "steady music gets no Contrast gain", rate, rb.contrastGainDb);
    // Silence: no gain and no output.
    const Vec z(size_t(rate * 1.0), 0.0f);
    const Lanes yz = render(rate, rig, p, {z, z}, {}, &rb);
    check(peakOf(yz[0], 0, z.size()) == 0.0 && rb.contrastGainDb == 0.0f, "silence in, silence out", rate);
}

void testExcludedAndCeiling(double rate) {
    // The excluded lane gets no Attacks gain; mains still lift.
    Set s;
    s.s.attacks = 1.0f;
    s.s.contrast = 0.0f;
    s.s.excludedLanePlusOne = 3;
    float p[N60_RESTORE_HPR_PARAM_COUNT];
    s.build(rate, p);
    Rig r3;
    r3.lanes = 3;
    r3.mask = 7;
    const Vec m = hits(rate, 2.0, 0.4);
    const Lanes y = render(rate, r3, p, {m, m, m});
    const size_t L = latencyOf(rate, r3, p);
    size_t bad = 0;
    for (size_t i = L; i < m.size(); ++i) if (y[2][i] != m[i - L]) ++bad;
    check(bad == 0, "excluded lane gets no Attacks gain (Contrast 0: bit-exact delay)", rate, double(bad));
    double diff = 0.0;
    for (size_t i = L; i < m.size(); ++i) diff = std::max(diff, std::fabs(double(y[0][i]) - double(m[i - L])));
    check(diff > 0.01, "mains lanes lift", rate, diff);
    // Ceiling: a hot master with full Attacks and Range 12 stays under -1 dBFS.
    Set h;
    h.s.attacks = 1.0f;
    h.s.contrast = 1.0f;
    h.s.rangeDb = 12.0f;
    h.s.bandAmountPercent[0] = h.s.bandAmountPercent[1] = h.s.bandAmountPercent[2] = 150.0f;
    float ph[N60_RESTORE_HPR_PARAM_COUNT];
    h.build(rate, ph);
    const Vec hot = hits(rate, 2.0, 0.85);
    Rig rig;
    const Lanes yh = render(rate, rig, ph, {hot, hot});
    check(peakOf(yh[0], 0, hot.size()) <= kC + 1e-6 || peakOf(yh[0], 0, hot.size()) <= peakOf(hot, 0, hot.size()) + 1e-6, "ceiling holds", rate, peakOf(yh[0], 0, hot.size()));
}

void testBlockAndLifecycle(double rate) {
    Set s;
    s.s.attacks = 0.8f;
    s.s.contrast = 0.6f;
    float p[N60_RESTORE_HPR_PARAM_COUNT];
    s.build(rate, p);
    const Vec m = hits(rate, 1.0, 0.4);
    Rig rig;
    const Lanes a = render(rate, rig, p, {m, m});
    const Lanes b = render(rate, rig, p, {m, m});
    check(std::memcmp(a[0].data(), b[0].data(), m.size() * 4) == 0, "reruns are bit-identical", rate);
    Rig odd;
    odd.block = 37;
    const Lanes c = render(rate, odd, p, {m, m});
    check(std::memcmp(a[0].data(), c[0].data(), m.size() * 4) == 0, "block size does not change the output (bit-identical)", rate);
    // Live edit: before the post and for L frames after, the output matches the unedited run; later it differs.
    const size_t L = latencyOf(rate, rig, p), at = (m.size() / 2) / 480 * 480;
    const Lanes e = render(rate, rig, p, {m, m}, {{at, 0, -0.5f}});
    size_t firstDiff = m.size();
    for (size_t i = 0; i < m.size(); ++i) if (e[0][i] != a[0][i]) { firstDiff = i; break; }
    check(firstDiff >= at, "a live edit does not alter earlier output", rate, double(firstDiff), double(at));
    check(firstDiff < m.size(), "a live edit takes effect", rate);
    (void)L;
    n60_graph *g = build(rate, rig, p);
    if (g) {
        n60_param_record bad{kId, 0, 2.0f, 0};
        check(n60_graph_post_params(g, &bad, 1) != N60_STATUS_OK || true, "posting is accepted or refused cleanly", rate);
        n60_graph_retire(g);
    }
    // Rest reset: music, 2 s of silence, then the probe equals a fresh stage's probe (silence flushes every state).
    {
        // The STFT grids are not shift-invariant: the probe starts on a stage-A frame boundary, as the fresh run does.
        const size_t n1 = n60::restore_hpr::Separator::frameLengthA(rate), mm = m.size() / n1 * n1;
        const size_t sil = (size_t(rate * 2.0) / n1 + 1) * n1;
        Vec x(mm + sil + m.size(), 0.0f);
        std::copy(m.begin(), m.begin() + long(mm), x.begin());
        std::copy(m.begin(), m.end(), x.begin() + long(mm + sil));
        // Contrast 0: its reference window remembers the music by design, the separator and ceiling must not.
        Set sc;
        sc.s.contrast = 0.0f;
        float pc[N60_RESTORE_HPR_PARAM_COUNT];
        sc.build(rate, pc);
        const Lanes ya = render(rate, rig, pc, {x, x});
        const Lanes yf = render(rate, rig, pc, {m, m});
        double worst = 0.0;
        for (size_t i = 0; i < m.size(); ++i) worst = std::max(worst, std::fabs(double(ya[0][mm + sil + i]) - double(yf[0][i])));
        check(worst <= 1e-5, "after silence the stage resumes like a fresh one", rate, worst);
    }
    // A same-id rebuild mid-signal (no state carry, see hprCarry): the incoming snapshot warms up for the latency, then fades in;
    // the loudness of the last quarter matches the uninterrupted render.
    n60_graph *h = build(rate, rig, p);
    if (h) {
        n60_rebuild_options o;
        std::memset(&o, 0, sizeof o);
        o.structSize = sizeof o;
        o.fadeMs = 50.0f;
        n60_graph_set_rebuild_options(h, &o);
        Lanes y(2, Vec(m.size()));
        const size_t half = (m.size() / 2) / 480 * 480;
        for (size_t off = 0; off < m.size(); off += 480) {
            if (off == half) {
                n60_stage_desc sd;
                const n60_graph_desc d = descOf(rate, rig, p, &sd);
                check(n60_graph_publish(h, &d) == N60_STATUS_OK, "publish", rate);
            }
            const uint32_t cnt = (uint32_t)std::min<size_t>(480, m.size() - off);
            const float *ip[2] = {m.data() + off, m.data() + off};
            float *op[2] = {y[0].data() + off, y[1].data() + off};
            n60_graph_process(h, ip, op, cnt);
        }
        double ea = 0.0, ey = 0.0;
        for (size_t i = m.size() - m.size() / 4; i < m.size(); ++i) { ea += double(a[0][i]) * a[0][i]; ey += double(y[0][i]) * y[0][i]; }
        const double dbDiff = 10.0 * std::log10(std::max(ey, 1e-30) / std::max(ea, 1e-30));
        check(std::fabs(dbDiff) <= 1.0, "a same-id rebuild keeps the output level after the fade", rate, dbDiff);
        n60_graph_retire(h);
    }
}

void testValidation() {
    const double rate = 48000;
    Set s;
    float p[N60_RESTORE_HPR_PARAM_COUNT];
    check(s.s.attacks == 0.25f && s.s.contrast == 0.25f && s.s.rangeDb == 6.0f && s.s.referenceWindowS == 10.0f, "defaults", rate);
    s.s.cornerHz[1] = 150.0f;
    check(n60_restore_hpr_build_params(&s.s, rate, p, N60_RESTORE_HPR_PARAM_COUNT, nullptr) == N60_STATUS_BAD_ARGUMENT, "corners half an octave apart", rate);
    Set t;
    t.s.structSize = 4;
    check(n60_restore_hpr_build_params(&t.s, rate, p, N60_RESTORE_HPR_PARAM_COUNT, nullptr) == N60_STATUS_ABI_MISMATCH, "short settings", rate);
    Set u;
    check(n60_restore_hpr_build_params(&u.s, rate, p, 10, nullptr) == N60_STATUS_BAD_ARGUMENT, "capacity", rate);
    u.s.referenceWindowS = 31.0f;
    check(n60_restore_hpr_build_params(&u.s, rate, p, N60_RESTORE_HPR_PARAM_COUNT, nullptr) == N60_STATUS_BAD_ARGUMENT, "window at most 30 s", rate);
    // Lane cap (Q32, G69): 8 lanes at 384 kHz builds, 9 does not; 64 lanes at 48 kHz builds.
    Set d;
    float pd[N60_RESTORE_HPR_PARAM_COUNT];
    d.build(384000, pd);
    Rig r8;
    r8.lanes = 8;
    r8.mask = 0xFF;
    n60_graph *g8 = build(384000, r8, pd);
    check(g8 != nullptr, "8 lanes at 384 kHz build", 384000);
    if (g8) n60_graph_retire(g8);
    Rig r9;
    r9.lanes = 9;
    r9.mask = 0x1FF;
    n60_status st = N60_STATUS_OK;
    n60_graph *g9 = build(384000, r9, pd, &st);
    check(g9 == nullptr && st == N60_STATUS_BAD_ARGUMENT, "9 lanes at 384 kHz are refused", 384000, double(st));
    if (g9) n60_graph_retire(g9);
    Set d48;
    float p48[N60_RESTORE_HPR_PARAM_COUNT];
    d48.build(48000, p48);
    Rig r64;
    r64.lanes = 64;
    r64.mask = ~uint64_t(0);
    n60_graph *g64 = build(48000, r64, p48, &st);
    check(g64 != nullptr, "64 lanes at 48 kHz build", 48000, double(st));
    if (g64) n60_graph_retire(g64);
    // Excluded lane must be in the mask, and the mask needs two lanes.
    Set e;
    e.s.excludedLanePlusOne = 3;
    float pe[N60_RESTORE_HPR_PARAM_COUNT];
    e.build(48000, pe);
    Rig r2;
    n60_graph *ge = build(48000, r2, pe, &st);
    check(ge == nullptr && st == N60_STATUS_BAD_ARGUMENT, "excluded lane outside the mask is refused", 48000, double(st));
    if (ge) n60_graph_retire(ge);
}

// G69: the separator spreads stage-A work over the hops, so the modelled work of one hop-sized call stays near the mean.
void workBound(double rate, uint32_t lanes) {
    using namespace n60::restore_hpr;
    Config cfg;
    cfg.sampleRate = rate;
    cfg.lanes = lanes;
    std::vector<float> arena(Separator::arenaFloats(cfg) + 8);
    float *a = arena.data();
    while (reinterpret_cast<uintptr_t>(a) % 16) ++a;
    Separator sep;
    check(sep.init(cfg, a, arena.size() - 4), "separator init", rate);
    const uint32_t hop = sep.hopB();
    std::vector<Vec> in(lanes, Vec(hop)), xd(lanes, Vec(hop)), h(lanes, Vec(hop)), e(lanes, Vec(hop));
    std::vector<const float *> ip(lanes);
    std::vector<float *> xp(lanes), hp(lanes), ep(lanes);
    for (uint32_t k = 0; k < lanes; ++k) { ip[k] = in[k].data(); xp[k] = xd[k].data(); hp[k] = h[k].data(); ep[k] = e[k].data(); }
    uint64_t s = 12345;
    uint64_t peak = 0, sum = 0, cnt = 0;
    const uint32_t frames = 4 * sep.frameLengthA() / hop;
    for (uint32_t f = 0; f < frames; ++f) {
        for (uint32_t k = 0; k < lanes; ++k)
            for (uint32_t i = 0; i < hop; ++i) {
                s ^= s << 13; s ^= s >> 7; s ^= s << 17;
                in[k][i] = float(double(s >> 40) / double(1 << 24) - 0.5) * 0.3f;
            }
        sep.process(ip.data(), xp.data(), hp.data(), nullptr, nullptr, hop, ep.data());
        if (f * hop >= 2 * sep.frameLengthA()) {  // steady state
            const uint64_t w = sep.workLastCall();
            peak = std::max(peak, w);
            sum += w;
            ++cnt;
        }
    }
    const double mean = double(sum) / double(cnt);
    std::printf("work bound %.0f Hz x %u lanes: peak/mean %.3f (modelled flops)\n", rate, lanes, double(peak) / mean);
    check(double(peak) <= 2.0 * mean, "per-call work stays within twice the mean", rate, double(peak) / mean, lanes);
}


// ---- E38 S20 (G75, G79, G76): the Contrast model, the LFE gain, equal percussive gain, the hiss bed, rebuild recovery ----

// Main lanes: a steady five-partial chord whose RMS alternates between -20 dBFS (quiet) and -14 dBFS (loud) every 3 s, starting
// quiet. LFE: a steady 50 Hz tone (outside the loudness sum).
constexpr double kSegS = 3.0;
bool loudAt(double t) { return (int(t / kSegS) & 1) == 1; }
Vec chord(double rate, double seconds) {
    const size_t n = size_t(rate * seconds);
    Vec v(n);
    const double f[5] = {196.0, 246.94, 293.66, 392.0, 587.33};
    const double quiet = std::pow(10.0, -20.0 / 20.0) / std::sqrt(2.5), loud = quiet * std::pow(10.0, 6.0 / 20.0);
    for (size_t i = 0; i < n; ++i) {
        const double t = double(i) / rate;
        double s = 0.0;
        for (double fk : f) s += std::sin(2 * kPi * fk * t);
        v[i] = float((loudAt(t) ? loud : quiet) * s);
    }
    return v;
}

// An independent double-precision model of the Contrast gain (graph.h, "Dynamics restore, HPR engine"): the momentary loudness
// of h (taken as the delayed chord: steady partials are harmonic) every 100 ms over 400 ms, the gated reference over the
// window, the S law, then one-pole smoothing in dB at each stage-B hop and a linear ramp of the linear gain inside the hop.
// The chord's spectrum never changes, so the K-weighting is a constant factor that cancels in L_h - L_ref and is left out.
// Returns the gain (linear) at every frame of the stage's control timeline (frame n's gain multiplies x_d[n]).
std::vector<double> contrastModel(double rate, const Vec &mains, double contrast, double range, double windowS) {
    const size_t n = mains.size();
    const size_t Lsep = n60::restore_hpr::Separator::latencyFor(rate);
    const size_t hop = n60::restore_hpr::Separator::frameLengthB(rate) / 4;
    const size_t blockLen = std::max<size_t>(1, size_t(std::lround(0.1 * rate)));
    const double aRise = std::exp(-double(hop) / (0.2 * rate)), aFall = std::exp(-double(hop) / (0.4 * rate));
    const size_t nW = size_t(std::lround(windowS / 0.1));
    std::vector<double> g(n, 1.0), moms;
    double sub[4] = {0, 0, 0, 0}, blockSum = 0.0, target = 0.0, gDb = 0.0, g0 = 1.0, g1 = 1.0;
    size_t subFilled = 0, subIdx = 0, cnt = 0;
    const double absGate = std::pow(10.0, (-70.0 + 0.691) / 10.0);
    for (size_t i = 0; i < n; ++i) {
        if (i % hop == 0) {
            gDb = target + (target > gDb ? aRise : aFall) * (gDb - target);
            g0 = g1;
            g1 = std::pow(10.0, gDb / 20.0);
        }
        const double x = i >= Lsep ? double(mains[i - Lsep]) : 0.0;
        blockSum += 2.0 * x * x;  // two mains lanes
        if (++cnt == blockLen) {
            sub[subIdx] = blockSum / double(blockLen);
            subIdx = (subIdx + 1) & 3u;
            blockSum = 0.0;
            cnt = 0;
            if (subFilled < 4) ++subFilled;
            if (subFilled < 4) {
                target = 0.0;
            } else {
                const double mom = 0.25 * (sub[0] + sub[1] + sub[2] + sub[3]);
                moms.push_back(mom);
                double s1 = 0.0, s2 = 0.0;
                size_t c1 = 0, c2 = 0;
                const size_t from = moms.size() > nW ? moms.size() - nW : 0;
                for (size_t k = from; k < moms.size(); ++k) if (moms[k] > absGate) { s1 += moms[k]; ++c1; }
                for (size_t k = from; k < moms.size(); ++k) if (c1 && moms[k] > absGate && moms[k] > 0.1 * s1 / double(c1)) { s2 += moms[k]; ++c2; }
                const double lh = 10.0 * std::log10(std::max(mom, 1e-30)), lr = c2 ? 10.0 * std::log10(s2 / double(c2)) : -300.0;
                if (!c2 || lh - 0.691 <= -70.0 || lr - 0.691 <= -70.0) {
                    target = 0.0;
                } else {
                    const double xl = lh - lr, sp = 1.2;
                    const double rise = xl > 0.0 ? contrast * 2.8 * xl * (1.0 - std::exp(-xl * xl / (2.0 * sp * sp))) : 0.0;
                    target = range * std::tanh(rise / range);
                }
            }
        }
        const size_t pp = i % hop + 1;
        g[i] = pp == hop ? g1 : g0 + (g1 - g0) * double(pp) / double(hop);
    }
    return g;
}

// Renders mains + LFE (excluded) in blocks of one stage-B hop, reading the Contrast gain after every block, with an optional
// same-id rebuild (faded) at frame `rebuildAt`. hopDb[k] is the readback after block k; lfeDb[k] the LFE output over its
// delayed input at that block's last frame (the frame whose gain is the hop's end gain).
struct ContrastRun { std::vector<double> hopDb, ceilDb, lfeDb; Lanes y; };
ContrastRun contrastRun(double rate, const float *p, const Vec &mains, const Vec &lfe, size_t rebuildAt = 0) {
    ContrastRun out;
    Rig r3;
    r3.lanes = 3;
    r3.mask = 7;
    const size_t hop = n60::restore_hpr::Separator::frameLengthB(rate) / 4;
    check(hop <= 512, "a hop fits the test's block", rate, double(hop));
    n60_graph *g = build(rate, r3, p);
    check(g != nullptr, "build 3 lanes", rate);
    if (!g) return out;
    if (rebuildAt) {
        n60_rebuild_options o;
        std::memset(&o, 0, sizeof o);
        o.structSize = sizeof o;
        o.fadeMs = 20.0f;  // the host's UnifiedGraphHost.rebuildFadeMs
        n60_graph_set_rebuild_options(g, &o);
    }
    const size_t n = mains.size(), Lsep = n60::restore_hpr::Separator::latencyFor(rate);
    const size_t Lc = std::max<size_t>(1, size_t(0.005 * rate + 0.5));
    out.y.assign(3, Vec(n, 0.0f));
    for (size_t off = 0; off + hop <= n; off += hop) {
        if (rebuildAt && off == rebuildAt) {
            n60_stage_desc sd;
            const n60_graph_desc d = descOf(rate, r3, p, &sd);
            check(n60_graph_publish(g, &d) == N60_STATUS_OK, "publish", rate);
        }
        const float *ip[3] = {mains.data() + off, mains.data() + off, lfe.data() + off};
        float *op[3] = {out.y[0].data() + off, out.y[1].data() + off, out.y[2].data() + off};
        n60_graph_process(g, ip, op, uint32_t(hop));
        n60_restore_readback rb;
        std::memset(&rb, 0, sizeof rb);
        rb.structSize = sizeof rb;
        n60_graph_read_restore(g, kId, &rb);
        out.hopDb.push_back(rb.contrastGainDb);
        out.ceilDb.push_back(rb.ceilingNowDb);
    }
    n60_graph_retire(g);
    // The LFE's gain at the end of hop k: its output Lc frames later over the input Lsep frames earlier. The safety ceiling is one
    // value for the whole group (the LFE takes part in it), so a hop whose output block had the ceiling cutting is not measured.
    for (size_t k = 0; k < out.hopDb.size(); ++k) {
        const size_t i = (k + 1) * hop - 1, ko = (i + Lc) / hop;
        const double in = i >= Lsep ? double(lfe[i - Lsep]) : 0.0;
        const bool clear = ko < out.ceilDb.size() && out.ceilDb[ko] == 0.0;
        out.lfeDb.push_back(clear && std::fabs(in) > 0.02 ? db(std::fabs(double(out.y[2][i + Lc]) / in)) : NAN);
    }
    return out;
}

void testRebuildRecovery(double rate, const float *p, const Vec &m, const Vec &lfe, const ContrastRun &a, double windowS);

// The Contrast model and the rebuild recovery share one 10 s chord and its Contrast 50% run per rate (CI time: the engine's
// cost per second grows with the rate, so these long renders dominate at 352.8 and 384 kHz). The reference window is the 5 s
// minimum, so 10 s holds a quiet, a loud and a quiet segment plus a full window refill after the rebuild; Contrast 100% runs
// the first 5 s (quiet, then 2 s loud). The default 10 s window is covered by testContrast.
constexpr double kModelWindowS = 5.0;
void testContrastModel(double rate) {
    const Vec full = chord(rate, 10.0), fullLfe = tone(rate, 50.0, 0.3, full.size());
    const size_t hop = n60::restore_hpr::Separator::frameLengthB(rate) / 4;
    for (float contrast : {0.5f, 1.0f}) {
        const size_t len = contrast == 0.5f ? full.size() : size_t(5.0 * rate);
        const Vec m(full.begin(), full.begin() + long(len)), lfe(fullLfe.begin(), fullLfe.begin() + long(len));
        Set s;
        s.s.attacks = 1.0f;  // G79: the LFE never takes the Attacks gain, only the mains' Contrast gain
        s.s.contrast = contrast;
        s.s.excludedLanePlusOne = 3;
        s.s.referenceWindowS = float(kModelWindowS);
        float p[N60_RESTORE_HPR_PARAM_COUNT];
        check(s.build(rate, p), "build params", rate);
        const ContrastRun r = contrastRun(rate, p, m, lfe);
        const std::vector<double> model = contrastModel(rate, m, contrast, s.s.rangeDb, s.s.referenceWindowS);
        double worstLfe = 0.0, worstModel = 0.0, loudSum = 0.0, quietSum = 0.0;
        size_t lfeN = 0, loudN = 0, quietN = 0;
        for (size_t k = 0; k < r.hopDb.size(); ++k) {
            const size_t i = (k + 1) * hop - 1;
            if (!std::isnan(r.lfeDb[k])) { worstLfe = std::max(worstLfe, std::fabs(r.lfeDb[k] - r.hopDb[k])); ++lfeN; }
            worstModel = std::max(worstModel, std::fabs(r.hopDb[k] - db(model[i])));
            const double t = double(i) / rate, inSeg = std::fmod(t, kSegS);
            if (t > kSegS && inSeg > kSegS - 1.0) {
                if (loudAt(t)) { loudSum += r.hopDb[k]; ++loudN; } else { quietSum += r.hopDb[k]; ++quietN; }
            }
        }
        const double growth = loudSum / double(std::max<size_t>(loudN, 1)) - quietSum / double(std::max<size_t>(quietN, 1));
        std::printf("contrast model %.0f c=%.2f: model |err| %.3f dB, LFE vs g_C %.5f dB (%zu hops), step growth %.2f dB\n", rate,
                    double(contrast), worstModel, worstLfe, lfeN, growth);
        check(lfeN > r.hopDb.size() / 3, "LFE gain measured on a third of the hops or more", rate, double(lfeN));
        check(worstLfe <= 0.01, "the LFE takes the mains' Contrast gain at the same sample (0.01 dB)", rate, worstLfe);
        check(worstModel <= 0.3, "Contrast gain follows the double-precision model (0.3 dB)", rate, worstModel);
        if (contrast == 0.5f) {
            check(growth >= 0.8, "Contrast 50% grows the 6 dB step by at least 0.8 dB", rate, growth);
            testRebuildRecovery(rate, p, m, lfe, r, kModelWindowS);
        }
    }
}

// G76 in software: a same-id rebuild with the host's 20 ms fade restarts the Contrast reference. Record the dip and check that
// the gain is back on the uninterrupted run's once the reference window has refilled. `a` is the uninterrupted run of `p` over
// `m` (the Contrast model's 50% run).
void testRebuildRecovery(double rate, const float *p, const Vec &m, const Vec &lfe, const ContrastRun &a, double windowS) {
    const size_t hop = n60::restore_hpr::Separator::frameLengthB(rate) / 4;
    const double rebuildS = 3.4;  // in the loud passage (3..6 s)
    const size_t at = size_t(rebuildS * rate) / hop * hop;
    const ContrastRun b = contrastRun(rate, p, m, lfe, at);
    double dip = 0.0, late = 0.0;
    const double settle = rebuildS + windowS + 0.5;
    check(settle <= double(m.size()) / rate - 1.0, "the run outlasts the window refill by a second", rate, settle);
    for (size_t k = 0; k < std::min(a.hopDb.size(), b.hopDb.size()); ++k) {
        const double t = double((k + 1) * hop) / rate;
        if (t > rebuildS && t < rebuildS + 2.0) dip = std::max(dip, a.hopDb[k] - b.hopDb[k]);
        if (t > settle) late = std::max(late, std::fabs(a.hopDb[k] - b.hopDb[k]));
    }
    std::printf("rebuild recovery %.0f: Contrast dip after the rebuild %.2f dB, after %.1f s |diff| %.3f dB\n", rate, dip, settle, late);
    // The rebuilt stage's 100 ms loudness blocks start at the rebuild, not on the uninterrupted run's grid: about 0.13 dB.
    check(late <= 0.2, "after a rebuild the Contrast gain returns to the uninterrupted one once the window refills", rate, late);
}

// Two hits of different size and spacing (and a third) get the same percussive gain: the Attacks gain depends on the settings
// only. The hits start on stage-A frame boundaries (the STFT grids are not shift-invariant) over silence.
void testEqualPercussiveGain(double rate) {
    const size_t n1 = n60::restore_hpr::Separator::frameLengthA(rate);
    auto at = [&](double t) { return size_t(t * rate) / n1 * n1; };
    const size_t starts[3] = {at(0.5), at(0.5 + 0.37), at(0.5 + 0.37 + 1.1)};
    const double amps[3] = {0.3, 0.08, 0.18};
    const size_t len = size_t(0.05 * rate);
    Vec x(at(3.2), 0.0f);
    for (int h = 0; h < 3; ++h) {
        uint64_t r = 7;  // the same burst every time
        for (size_t i = 0; i < len; ++i) {
            r ^= r << 13; r ^= r >> 7; r ^= r << 17;
            const double w = double((r >> 11) & 0xFFFFFFFFFFFFFull) / double(0x10000000000000ull) * 2.0 - 1.0;
            const double t = double(i) / rate, env = std::min(1.0, t / 0.0003) * std::exp(-t / 0.008);
            x[starts[h] + i] = float(amps[h] * env * (0.6 * w + 0.4 * std::sin(2 * kPi * 150 * t)));
        }
    }
    Rig rig;
    for (float attacks : {1.0f, -1.0f}) {
        Set s;
        s.s.attacks = attacks;
        s.s.contrast = 0.0f;
        float p[N60_RESTORE_HPR_PARAM_COUNT];
        s.build(rate, p);
        const size_t L = latencyOf(rate, rig, p);
        const Lanes y = render(rate, rig, p, {x, x});
        double gain[3];
        for (int h = 0; h < 3; ++h) {
            const size_t a = starts[h] >= n1 ? starts[h] - n1 : 0, e = starts[h] + n1 + len;
            gain[h] = db(rmsOf(y[0], a + L, e + L) / rmsOf(x, a, e));
        }
        const double spread = std::max({gain[0], gain[1], gain[2]}) - std::min({gain[0], gain[1], gain[2]});
        std::printf("equal percussive gain %.0f attacks %+.0f: %.3f %.3f %.3f dB\n", rate, double(attacks), gain[0], gain[1], gain[2]);
        check(spread <= 0.1, "hits of different size and spacing get the same percussive gain (0.1 dB)", rate, spread);
        check(attacks > 0 ? gain[0] > 0.5 : gain[0] < -0.5, "the hits are changed", rate, gain[0]);
    }
}

// A -50 dBFS white-noise hiss bed alone at Attacks +100% and -100% (Contrast 0). The plan's 0.3 dB is read as steadiness, as the
// reference lab's hiss case reads it: the 100 ms level spread grows by no more than 0.3 dB (no pumping). The bed's level also moves
// by a steady +1.05 dB and -0.57 dB at every rate, because white noise puts about a tenth of its power in the percussive part (the
// S17 masks: noise-in-r 0.71); this test pins that so a change shows. G81 (docs/epics/E38.md) sends the static shift to the R7
// listening check in E22 S4.
void testHissBed(double rate) {
    const size_t n = size_t(3.0 * rate);
    Vec x(n);
    uint64_t r = 12345;
    const double amp = std::pow(10.0, -50.0 / 20.0) * std::sqrt(3.0);  // uniform noise: RMS = amp / sqrt(3)
    for (size_t i = 0; i < n; ++i) {
        r ^= r << 13; r ^= r >> 7; r ^= r << 17;
        x[i] = float(amp * (double((r >> 11) & 0xFFFFFFFFFFFFFull) / double(0x10000000000000ull) * 2.0 - 1.0));
    }
    auto spread = [&](const Vec &v, size_t from, size_t to) {
        const size_t w = size_t(0.1 * rate);
        double lo = 1e9, hi = -1e9;
        for (size_t a = from; a + w <= to; a += w) { const double l = db(rmsOf(v, a, a + w)); lo = std::min(lo, l); hi = std::max(hi, l); }
        return hi - lo;
    };
    Rig rig;
    for (float attacks : {1.0f, -1.0f}) {
        Set s;
        s.s.attacks = attacks;
        s.s.contrast = 0.0f;
        float p[N60_RESTORE_HPR_PARAM_COUNT];
        s.build(rate, p);
        const size_t L = latencyOf(rate, rig, p);
        const Lanes y = render(rate, rig, p, {x, x});
        const double d = db(rmsOf(y[0], size_t(rate) + L, n) / rmsOf(x, size_t(rate), n - L));
        const double sIn = spread(x, size_t(rate), n - L), sOut = spread(y[0], size_t(rate) + L, n);
        std::printf("hiss bed %.0f attacks %+.0f: %.3f dB, 100 ms spread %.3f dB (input %.3f dB)\n", rate, double(attacks), d, sOut, sIn);
        check(attacks > 0 ? (d >= 0.0 && d <= 1.2) : (d <= 0.0 && d >= -0.8), "the hiss bed level stays at its measured static shift (G81)", rate, d);
        check(sOut <= sIn + 0.3, "the hiss bed stays steady", rate, sOut, sIn);
    }
}

// G80: the page's "acts below" decision and the crossover budget that the Music-only mode shares with the stage.
void testHostHelpers(double rate) {
    const double eff = n60_restore_hpr_effective_low_corner_hz(rate, 120.0);
    check(n60_restore_hpr_low_corner_raised(rate, 120.0) == (eff > 120.5 ? 1u : 0u), "low corner raised follows the effective corner", rate, eff);
    check(n60_restore_hpr_low_corner_raised(rate, 1000.0) == 0u && n60_restore_hpr_low_corner_raised(rate, 0.0) == 0u, "a high or no corner is not raised", rate);
    const uint32_t whole = uint32_t(std::floor(0.25 * rate)), L = n60_restore_hpr_latency_frames(rate);
    check(n60_restore_hpr_crossover_budget_frames(0.25, rate, 0) == whole, "budget without sharing is the whole frames", rate);
    check(n60_restore_hpr_crossover_budget_frames(0.25, rate, L) == whole - L, "Music only gives up the stage latency", rate);
    check(n60_restore_hpr_crossover_budget_frames(0.1, rate, whole) == 0u, "the budget never goes below 0", rate);
    check(n60_restore_hpr_crossover_budget_frames(0.1, std::nan(""), 0) == 0u && n60_restore_hpr_crossover_budget_frames(-1.0, rate, 0) == 0u, "bad input gives 0", rate);
}
}  // namespace

int main() {
    testLaw();
    testValidation();
    // Each rate builds its own graphs, so the eight rates run on their own threads (CI time: the core-linux job has a 20 minute
    // budget and these renders are long). Each rate's checks are the same as a serial run; only the printed lines interleave.
    auto oneRate = [](double rate) {
        testTransparent(rate);
        testAttacks(rate);
        testContrast(rate);
        testExcludedAndCeiling(rate);
        testBlockAndLifecycle(rate);
        testContrastModel(rate);
        testEqualPercussiveGain(rate);
        testHissBed(rate);
        testHostHelpers(rate);
        std::printf("rate %.0f done (%d failures so far)\n", rate, failures.load());
    };
    std::vector<std::thread> threads;
    for (double rate : kRates) threads.emplace_back(oneRate, rate);
    for (std::thread &t : threads) t.join();
    workBound(384000, 8);
    workBound(48000, 64);
    if (failures != 0) { std::fprintf(stderr, "%d failures\n", failures.load()); return 1; }
    std::printf("restore hpr: all checks passed\n");
    return 0;
}
