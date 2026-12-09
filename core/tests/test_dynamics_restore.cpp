// E38 S13 (docs/epics/E38.md design note I7): the DYN_RESTORE stage at the eight standard rates. The shared band split
// leaves the multiband bit-identical (golden hashes) and sums to an all-pass; the safety ceiling holds sample peaks, the 4x
// true peak and never drops below the input; punch lifts onsets of a compressed and limited master and contrast follows a
// double model of the gain law; steady tones get no lift and no distortion; the -70 dBFS floor, link and the excluded LFE
// lane; rate independence of the lift trajectory and of the corners; click-free live edits; latency, rest reset, carry on
// rebuild, bit-identical reruns, zero allocation, and the parameter builder.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <vector>

#include "mb_golden.inc"
#include "band_split.hpp"
#include "halfband.hpp"

static std::atomic<bool> armed{false};
static std::atomic<long> allocs{0};
static void *countedAlloc(std::size_t n) {
    if (armed.load()) allocs.fetch_add(1);
    return std::malloc(n ? n : 1);
}
void *operator new(std::size_t n) { return countedAlloc(n); }
void *operator new[](std::size_t n) { return countedAlloc(n); }
void operator delete(void *p) noexcept { std::free(p); }
void operator delete[](void *p) noexcept { std::free(p); }
void operator delete(void *p, std::size_t) noexcept { std::free(p); }
void operator delete[](void *p, std::size_t) noexcept { std::free(p); }

namespace {
int failures = 0;
void check(bool ok, const char *what, double rate, double a = 0, double b = 0) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.0f (%g, %g)\n", what, rate, a, b); ++failures; }
}
using Vec = std::vector<float>;
using Lanes = std::vector<Vec>;
constexpr double kPi = 3.14159265358979323846;
constexpr uint32_t kId = 7;
constexpr double kC = 0.891250938;  // -1 dBFS
const double kRates[8] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

double db(double x) { return 20.0 * std::log10(std::max(x, 1e-30)); }
uint32_t latencyOf(double rate) { return (uint32_t)std::lround(rate * 1e-3); }

struct P {
    float p[N60_RESTORE_PARAM_COUNT];
    // The tests keep their original (amount, character) vocabulary: character 1 is Punch only, 0 Contrast only. Attacks =
    // amount min(1, 2 character) and Contrast = amount (1 - character)^2 (the weights of the retired law).
    explicit P(double rate, float amount = 0.5f, float character = 0.5f) {
        n60_restore_settings s;
        std::memset(&s, 0, sizeof s);
        s.structSize = sizeof s;
        n60_restore_default_settings(&s);
        s.attacks = amount * std::min(1.0f, 2.0f * character);
        s.contrast = amount * (1.0f - character) * (1.0f - character);
        uint32_t n = 0;
        if (n60_restore_build_params(&s, rate, p, N60_RESTORE_PARAM_COUNT, &n) != N60_STATUS_OK || n != N60_RESTORE_PARAM_COUNT) {
            std::fprintf(stderr, "FAIL build params\n");
            ++failures;
        }
    }
};

struct Rig {
    uint32_t lanes = 2;
    uint64_t mask = 3;
    bool comp = false, prot = false, restore = true;
    uint32_t block = 480;
};
const float kComp[10] = {-30, 6, 0, 1, 100, 0, 0, 0, 0, 1};
const float kProt[7] = {1, -1, 1, 50, 1, 0, 1};

n60_graph_desc descOf(double rate, const Rig &rig, const float *p, n60_stage_desc *s) {
    uint32_t n = 0;
    auto add = [&](uint32_t kind, uint32_t id, const float *params, uint32_t count, uint64_t mask) {
        std::memset(&s[n], 0, sizeof s[n]);
        s[n].structSize = sizeof s[n];
        s[n].kind = kind;
        s[n].stageId = id;
        s[n].laneA = mask ? 0 : N60_LANE_ALL;
        s[n].laneMask = mask;
        s[n].params = params;
        s[n].paramCount = count;
        ++n;
    };
    if (rig.comp) add(N60_STAGE_COMPRESSOR, 3, kComp, 10, 0);
    if (rig.restore) add(N60_STAGE_DYN_RESTORE, kId, p, N60_RESTORE_PARAM_COUNT, rig.mask);
    if (rig.prot) add(N60_STAGE_PROTECTION, 9, kProt, 7, 0);
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 512;
    d.inputChannels = d.outputChannels = rig.lanes;
    d.stages = s;
    d.stageCount = n;
    return d;
}

n60_graph *build(double rate, const Rig &rig, const float *p, n60_status *st = nullptr) {
    n60_stage_desc s[3];
    const n60_graph_desc d = descOf(rate, rig, p, s);
    n60_graph *g = nullptr;
    const n60_status r = n60_graph_build(&d, &g);
    if (st) *st = r;
    return r == N60_STATUS_OK ? g : nullptr;
}

struct Post {
    size_t at;
    uint32_t idx;
    float value;
};

Lanes run(n60_graph *g, const Lanes &in, uint32_t block = 480, const std::vector<Post> &posts = {}) {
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

// One graph run: builds, runs, retires.
Lanes render(double rate, const Rig &rig, const float *p, const Lanes &in, const std::vector<Post> &posts = {}) {
    n60_graph *g = build(rate, rig, p);
    check(g != nullptr, "build", rate);
    if (!g) return Lanes(in.size(), Vec(in[0].size(), 0.0f));
    Lanes o = run(g, in, rig.block, posts);
    n60_graph_retire(g);
    return o;
}

double rmsOf(const Vec &v, size_t from, size_t to) {
    double s = 0.0;
    to = std::min(to, v.size());
    if (to <= from) return 0.0;
    for (size_t i = from; i < to; ++i) s += double(v[i]) * v[i];
    return std::sqrt(s / double(to - from));
}

// Seeded white noise (xorshift) and Kellet's pink filter, scaled to unit RMS.
struct Noise {
    uint64_t s;
    explicit Noise(uint64_t seed) : s(seed * 2654435761ull + 1) {}
    double next() {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17;
        return double((s >> 11) & 0xFFFFFFFFFFFFFull) / double(0x10000000000000ull) * 2.0 - 1.0;
    }
};
// Pink noise, the same analogue signal at every rate: Kellet's filter (designed at 48 kHz) with its one-pole corners kept
// in Hz (pole^(48000/rate)) and its flat terms scaled by rate/48000 so the shape per Hz is the same, then an LR4 low-pass at
// 20 kHz so no rate adds ultrasonic noise; RMS normalised to 1.
Vec pink(double rate, size_t n, uint64_t seed) {
    Noise r(seed);
    const double k = rate / 48000.0;
    auto pole = [&](double p) { return std::pow(p, 1.0 / k); };
    const double a0 = pole(0.99886), a1 = pole(0.99332), a2 = pole(0.96900), a3 = pole(0.86650), a4 = pole(0.55000);
    double b0 = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0, b5 = 0, b6 = 0;
    n60::bsplit::Bq lp = n60::bsplit::identityBq();
    n60::bsplit::designBq(false, rate, 20000.0, n60::bsplit::kQ, lp);
    n60::bsplit::BqState s1{0, 0}, s2{0, 0};
    std::vector<double> v(n);
    double s = 0.0;
    for (size_t i = 0; i < n; ++i) {
        const double w = r.next();
        b0 = a0 * b0 + w * 0.0555179; b1 = a1 * b1 + w * 0.0750759; b2 = a2 * b2 + w * 0.1538520;
        b3 = a3 * b3 + w * 0.3104856; b4 = a4 * b4 + w * 0.5329522; b5 = -0.7616 * b5 - w * 0.0168980 * k;
        const double x = b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362 * k;
        b6 = w * 0.115926 * k;
        v[i] = n60::bsplit::runBqD(lp, s2, n60::bsplit::runBqD(lp, s1, x));
        s += v[i] * v[i];
    }
    const double g = 1.0 / std::sqrt(s / double(n));
    Vec o(n);
    for (size_t i = 0; i < n; ++i) o[i] = float(v[i] * g);
    return o;
}

// A drum-like hit every `period` s: 150 Hz and 1.2 kHz partials under a 0.5 ms attack and an 80 ms decay, plus a quiet
// steady bed (a 440 Hz tone at -30 dB relative). Defined in continuous time so every rate renders the same music.
Vec hits(double rate, double seconds, double amp, double period = 0.3) {
    const size_t n = size_t(rate * seconds);
    Vec v(n);
    for (size_t i = 0; i < n; ++i) {
        const double t = double(i) / rate;
        const double th = std::fmod(t, period);
        const double env = std::min(1.0, th / 0.0005) * std::exp(-th / 0.08);
        const double x = env * (0.7 * std::sin(2 * kPi * 150 * th) + 0.3 * std::sin(2 * kPi * 1200 * th)) + 0.0316 * std::sin(2 * kPi * 440 * t);
        v[i] = float(amp * x);
    }
    return v;
}
// The punch test's synthetic master (slice S13): 1 kHz and pink-noise hits with a 1 ms attack and a 200 ms decay (to -60
// dB, exponential) every 500 ms over a steady pink bed 24 dB below the hits' peak.
Vec master(double rate, double seconds, double amp) {
    const size_t n = size_t(rate * seconds);
    const Vec hp = pink(rate, n, 5), bed = pink(rate, n, 6);
    Vec v(n);
    for (size_t i = 0; i < n; ++i) {
        const double th = std::fmod(double(i) / rate, 0.5);
        const double env = std::min(1.0, th / 0.001) * std::exp(-th * 6.907755 / 0.2);
        v[i] = float(amp * (env * (0.6 * std::sin(2 * kPi * 1000 * th) + 0.25 * hp[i]) + 0.063 * 0.25 * bed[i]));
    }
    return v;
}
Vec tone(double rate, double hz, double amp, size_t n, double phase = 0.0) {
    Vec v(n);
    for (size_t i = 0; i < n; ++i) v[i] = float(amp * std::sin(2 * kPi * hz * double(i) / rate + phase));
    return v;
}

// 4x true peak: two passes of the shared Kaiser half-band interpolator.
Vec up2(const Vec &x) {
    float h[2 * n60::kHalfbandK];
    n60::halfbandOddTaps(h);
    const int K = int(n60::kHalfbandK), n = int(x.size());
    Vec y(2 * x.size());
    for (int i = 0; i < n; ++i) {
        y[2 * i] = x[i];
        double s = 0.0;
        for (int j = 0; j < 2 * K; ++j) {
            const int at = i + K - j;
            if (at >= 0 && at < n) s += double(h[j]) * x[at];
        }
        y[2 * i + 1] = float(2.0 * s);
    }
    return y;
}
double truePeak(const Vec &x, size_t from, size_t to) {
    const Vec seg(x.begin() + long(from), x.begin() + long(std::min(to, x.size())));
    const Vec u = up2(up2(seg));
    double m = 0.0;
    for (size_t i = 64; i + 64 < u.size(); ++i) m = std::max(m, double(std::fabs(u[i])));
    return m;
}

// ---------------------------------------------------------------------------------------------------------------------
// Golden hashes: the multiband's 29/43/44/73-value blocks through the shared split are bit-identical to the code before
// this slice (combined FNV of mb_golden.inc scenarios 0..4, legacy and widened, and three 43-value scenarios).
uint64_t sc43(int which, double rate) {
    golden::Legacy m;
    if (which == 1) { m.p[41] = 20; m.p[38] = m.p[39] = 1; }
    if (which == 2) { m.p[42] = 64; m.p[26] = 1; m.p[27] = 1; m.p[30] = 1; }
    n60_graph *g = golden::buildBlock(rate, m.p, 43);
    if (!g) return 0;
    golden::Vec l, r;
    const size_t n = (size_t)(rate * 0.35);
    golden::signal(rate, n, l, r);
    golden::Vec ol(n), orr(n);
    for (size_t off = 0; off < n; off += 512) {
        const uint32_t c = (uint32_t)std::min<size_t>(512, n - off);
        const float *ip[2] = {l.data() + off, r.data() + off};
        float *op[2] = {ol.data() + off, orr.data() + off};
        n60_graph_process(g, ip, op, c);
        if (off == 512 * 8) {
            n60_param_record rec[2] = {{5, 1, 150.0f, 0}, {5, 2, 3000.0f, 0}};
            n60_graph_post_params(g, rec, 2);
        }
    }
    n60_graph_retire(g);
    return golden::hashOf(ol, orr);
}
struct Gold { double rate; unsigned long long hash; };
const Gold kGold[] = {
    {44100, 0xd282b4c44104dfa7ull}, {48000, 0x24bf532cd591ded8ull}, {88200, 0x4e5ed117eb44cfb6ull}, {96000, 0x4a97aa494ad27bc4ull},
    {176400, 0x225b1e778e488aefull}, {192000, 0xfa4f9ea4e58b62cbull}, {352800, 0xf87fc0cd55cfbd61ull}, {384000, 0xf78fc251a4069acfull},
};
void testGolden(double rate) {
    uint64_t h = 1469598103934665603ull;
    auto mix = [&](uint64_t v) { for (int k = 0; k < 8; ++k) { h ^= (v >> (8 * k)) & 0xFF; h *= 1099511628211ull; } };
    for (int w = 0; w < 5; ++w) {
        const uint64_t a = golden::scenario(w, rate), b = golden::scenario(w, rate, true);
        check(a == b, "multiband legacy and widened blocks render identically", rate, w);
        mix(a);
        mix(b);
    }
    for (int w = 0; w < 3; ++w) mix(sc43(w, rate));
#if defined(__APPLE__) && defined(__aarch64__)
    for (const Gold &g : kGold) {
        if (g.rate == rate) check(h == g.hash, "multiband golden hash unchanged by the shared split", rate, double(h & 0xFFFFFF), double(g.hash & 0xFFFFFF));
    }
#endif
}

// Split: amount 0 is the delayed all-pass (exactly, no ceiling work), flat within 0.01 dB from 20 Hz to 0.45 x rate.
void testSplit(double rate) {
    const uint32_t L = latencyOf(rate);
    P a(rate, 0.0f);
    const size_t n = size_t(rate * 0.5);
    const double fs[] = {20, 63, 120, 400, 1000, 3500, 8000, 15000, 0.4 * rate};
    for (double f : fs) {
        const Vec x = tone(rate, f, 0.25, n);
        const Lanes o = render(rate, Rig{}, a.p, {x, x});
        const size_t span = size_t(std::floor(double(n / 2 - L) * f / rate) * rate / f);  // whole periods
        const double lv = db(rmsOf(o[0], n / 2 + L, n / 2 + L + span) / rmsOf(x, n / 2, n / 2 + span));
        check(std::fabs(lv) <= 0.01, "amount 0 bands sum flat", rate, f, lv);
    }
    // Amount 0 output equals a full-amount render of a signal far below any lift (bands sum exactly to the reference).
    n60_restore_readback rb;
    n60_graph *g = build(rate, Rig{}, a.p);
    const Vec x = hits(rate, 1.0, 0.5);
    run(g, {x, x});
    std::memset(&rb, 0, sizeof rb);
    rb.structSize = sizeof rb;
    check(n60_graph_read_restore(g, kId, &rb) == N60_STATUS_OK, "readback", rate);
    check(rb.liftMaxDb[0] == 0.0f && rb.liftMaxDb[1] == 0.0f && rb.liftMaxDb[2] == 0.0f && rb.ceilingMaxDb == 0.0f, "amount 0 never lifts", rate,
          rb.liftMaxDb[1]);
    check(rb.latencyFrames == L, "readback latency", rate, rb.latencyFrames, L);
    n60_graph_retire(g);
}

// Ceiling: loud transients near full scale at full amount and range.
void testCeiling(double rate) {
    P full(rate, 1.0f, 0.7f), zero(rate, 0.0f);
    full.p[2] = 12.0f;
    const Vec x = hits(rate, 2.0, 1.0);
    Vec x2 = x;
    for (float &v : x2) v *= 0.9f;
    const Lanes y = render(rate, Rig{}, full.p, {x, x2});
    const Lanes r = render(rate, Rig{}, zero.p, {x, x2});
    const size_t n = x.size();
    double worst = -1.0, minRms = 1e9;
    for (int k = 0; k < 2; ++k) {
        for (size_t i = 0; i < n; ++i) worst = std::max(worst, std::fabs(double(y[k][i])) - std::max(kC, std::fabs(double(r[k][i]))));
        const size_t w = size_t(rate * 1e-3);
        for (size_t i = 0; i + w <= n; i += w) {
            const double rr = rmsOf(r[k], i, i + w);
            if (rr > 1e-4) minRms = std::min(minRms, db(rmsOf(y[k], i, i + w) / rr));
        }
        const double tpY = db(truePeak(y[k], 0, n)), tpR = db(truePeak(r[k], 0, n));
        check(tpY <= std::max(-1.0, tpR) + 0.5, "4x true peak within 0.5 dB of the ceiling", rate, tpY, tpR);
    }
    check(worst <= 0.0, "no sample above max(C, |r|)", rate, worst);
    // The same at block sizes 1, 37 and 512 (the ceiling's queue and boxcar cross block boundaries): exact.
    for (uint32_t block : {1u, 37u, 512u}) {
        Rig rb;
        rb.block = block;
        const Lanes yb = render(rate, rb, full.p, {x, x2});
        const Lanes rbr = render(rate, rb, zero.p, {x, x2});
        double wb = -1.0;
        for (int k = 0; k < 2; ++k)
            for (size_t i = 0; i < n; ++i) wb = std::max(wb, std::fabs(double(yb[k][i])) - std::max(kC, std::fabs(double(rbr[k][i]))));
        check(wb <= 0.0, "no sample above max(C, |r|) at any block size", rate, double(block), wb);
    }
    check(minRms >= -0.1, "1 ms RMS never more than 0.1 dB below the input", rate, minRms);
    n60_graph *g = build(rate, Rig{}, full.p);
    run(g, {x, x2});
    n60_restore_readback rb;
    std::memset(&rb, 0, sizeof rb);
    rb.structSize = sizeof rb;
    n60_graph_read_restore(g, kId, &rb);
    check(rb.ceilingMaxDb > 0.0f, "the ceiling reports its work near full scale", rate, rb.ceilingMaxDb);
    n60_graph_retire(g);
    // Far below the ceiling, c stays 1: no reduction is reported.
    Vec q = x, q2 = x2;
    for (float &v : q) v *= 0.1f;
    for (float &v : q2) v *= 0.1f;
    g = build(rate, Rig{}, full.p);
    run(g, {q, q2});
    std::memset(&rb, 0, sizeof rb);
    rb.structSize = sizeof rb;
    n60_graph_read_restore(g, kId, &rb);
    check(rb.ceilingMaxDb == 0.0f && rb.liftMaxDb[0] > 0.5f, "c = 1 far below the ceiling", rate, rb.ceilingMaxDb, rb.liftMaxDb[0]);
    n60_graph_retire(g);
}

// Onset (first 5 ms) against sustain (50..150 ms) of each hit after the first second, in dB, averaged.
// The stage's fixed unity top band (E38 G37): corner 2 at 10 kHz when it is below 0.45 fs; returns the split's band count.
uint32_t topCorner(n60::bsplit::XCoef &k, uint32_t *sec, uint32_t *apN, double rate) {
    if (!(10000.0 < 0.45 * rate)) return 3;
    n60::bsplit::designCorner(k, sec[2], apN[2], false, rate, 2, 10000.0f);
    return 4;
}

// Band b of x through the stage's own split (band_split.hpp), so a band's level is read on that band alone.
Vec bandOf(double rate, const float *p, const Vec &x, uint32_t band) {
    using namespace n60::bsplit;
    XCoef k;
    uint32_t sec[kMaxCorners] = {}, apN[kMaxCorners] = {};
    designCorner(k, sec[0], apN[0], false, rate, 0, p[11]);
    designCorner(k, sec[1], apN[1], false, rate, 1, p[12]);
    const uint32_t nS = topCorner(k, sec, apN, rate);
    LaneState sl, sr;
    std::memset(&sl, 0, sizeof sl);
    std::memset(&sr, 0, sizeof sr);
    Vec y(x.size());
    float bl[4][kChunk], br[4][kChunk];
    float *pl[4] = {bl[0], bl[1], bl[2], bl[3]}, *pr[4] = {br[0], br[1], br[2], br[3]};
    for (size_t off = 0; off < x.size(); off += kChunk) {
        const uint32_t cn = (uint32_t)std::min<size_t>(kChunk, x.size() - off);
        n60::simd::f64x2 in[kChunk];
        for (uint32_t i = 0; i < cn; ++i) in[i] = n60::simd::toDouble(x[off + i], x[off + i]);
        splitChunk(k, sl, sr, sec, apN, nS, true, in, cn, pl, pr);
        for (uint32_t i = 0; i < cn; ++i) y[off + i] = bl[band][i];
    }
    return y;
}

double onsetRatio(const Vec &y, double rate, double period, size_t shift) {
    double sum = 0.0;
    int count = 0;
    for (double t = 1.0; t + period <= double(y.size()) / rate; t += period) {
        const size_t s = size_t(std::lround(t * rate)) + shift;
        const double on = rmsOf(y, s, s + size_t(0.005 * rate));
        const double su = rmsOf(y, s + size_t(0.05 * rate), s + size_t(0.15 * rate));
        sum += db(on / su);
        ++count;
    }
    return count ? sum / count : 0.0;
}

// Punch: a master through the compressor (1 ms attack, makes the onsets flat) and the limiter, restore between them.
void testPunch(double rate) {
    Rig rig;
    rig.comp = rig.prot = true;
    const Vec x = master(rate, 4.5, 0.5);
    const size_t shift = 0;
    P zero(rate, 0.0f);
    const Lanes r = render(rate, rig, zero.p, {x, x});
    n60_graph *gl = build(rate, rig, zero.p);
    const size_t lat = gl ? n60_graph_latency_frames(gl) : 0;
    if (gl) n60_graph_retire(gl);
    const double base = onsetRatio(r[0], rate, 0.5, lat + shift);
    double rise[2] = {0, 0};
    const float amounts[2] = {0.5f, 1.0f};
    for (int a = 0; a < 2; ++a) {
        P p(rate, amounts[a], 0.5f);
        const Lanes y = render(rate, rig, p.p, {x, x});
        rise[a] = onsetRatio(y[0], rate, 0.5, lat) - base;
        check(rise[a] <= double(p.p[2]) + 0.05, "punch never above the range", rate, rise[a]);
    }
    check(rise[0] >= 2.0, "punch at 50% lifts onsets by at least 2 dB", rate, rise[0]);
    check(rise[1] >= 4.0, "punch at 100% lifts onsets by at least 4 dB", rate, rise[1]);
    P c(rate, 1.0f, 0.0f);
    const Lanes yc = render(rate, rig, c.p, {x, x});
    const double rc = onsetRatio(yc[0], rate, 0.5, lat) - base;
    check(rc <= 0.5, "contrast only raises the onset ratio by at most 0.5 dB", rate, rc);
    // Band amount 0: a hit wholly in the low band (30 Hz, LR4 leakage into the mid band -48 dB) is left as it was, read over
    // whole periods of the low band through the same split.
    Vec lo(x.size());
    for (size_t i = 0; i < lo.size(); ++i) {
        const double th = std::fmod(double(i) / rate, 0.3);
        // A 60 ms raised-cosine attack and a 40 ms decay (-52 dB at the next hit), so the hit stays inside the low band.
        const double att = th < 0.06 ? 0.5 - 0.5 * std::cos(kPi * th / 0.06) : 1.0;
        lo[i] = float(0.3 * att * std::exp(-std::max(0.0, th - 0.06) / 0.04) * std::sin(2 * kPi * 30 * th));
    }
    P b(rate, 1.0f, 1.0f);
    b.p[8] = 0.0f;
    const Lanes ylo = render(rate, Rig{}, b.p, {lo, lo});
    const Lanes rlo = render(rate, Rig{}, zero.p, {lo, lo});
    // The low band's level, read through the same split: the mid band's lift of the hit's onset skirt is not the low band.
    const Vec yl = bandOf(rate, b.p, ylo[0], 0), rl = bandOf(rate, b.p, rlo[0], 0);
    double worst = 0.0;
    const size_t w = size_t(std::lround(rate / 30.0));  // one period
    for (size_t i = size_t(rate * 0.5); i + w <= lo.size(); i += w) {
        const double rr = rmsOf(rl, i, i + w);
        if (rr > 1e-3) {
            const double e = std::fabs(db(rmsOf(yl, i, i + w) / rr));
            worst = std::max(worst, e);
        }
    }
    check(worst <= 0.1, "band amount 0 leaves its band within 0.1 dB", rate, worst);
}

// A double model of the contrast path (character 0): the same LR4 split with the unity top band (band_split.hpp), the low
// band's detector high-pass, per-step mean squares into 50 ms and window one-poles, the dead zone (low band 2 dB, others 1
// dB), the contrast weight 3, knee, range, Amount
// and floor ease, and the 0.15 / 20 ms smoothing; gains interpolated linearly over each control step. Returns
// y = sum g_b x_b + x_top (undelayed).
Vec contrastModel(double rate, const float *p, const Vec &x) {
    using namespace n60::bsplit;
    const uint32_t D = std::max<uint32_t>(1, (uint32_t)std::lround(rate / 48000.0));
    const double fc = rate / D;
    auto pole = [&](double ms) { return std::exp(-1.0 / (ms * 1e-3 * fc)); };
    XCoef k;
    uint32_t sec[kMaxCorners] = {}, apN[kMaxCorners] = {};
    designCorner(k, sec[0], apN[0], false, rate, 0, p[11]);
    designCorner(k, sec[1], apN[1], false, rate, 1, p[12]);
    const uint32_t nS = topCorner(k, sec, apN, rate);
    Bq hp = identityBq();
    const bool hpOn = p[6] > 0.0f && designBq(true, rate, double(p[6]), kQ, hp);
    BqState hs{0, 0};
    LaneState sl, sr;
    std::memset(&sl, 0, sizeof sl);
    std::memset(&sr, 0, sizeof sr);
    const double cS = pole(70), cR = pole(double(p[5]) * 1000.0), rise = pole(0.15), fall = pole(20.0);
    double msS[3] = {1e-12, 1e-12, 1e-12}, msR[3] = {1e-12, 1e-12, 1e-12}, G[3] = {0, 0, 0}, acc[3] = {0, 0, 0};
    double gCur[3] = {1, 1, 1}, gInc[3] = {0, 0, 0};
    uint32_t count = 0, ramp = D;
    Vec y(x.size());
    float bl[4][kChunk] = {}, br[4][kChunk];
    float *pl[4] = {bl[0], bl[1], bl[2], bl[3]}, *pr[4] = {br[0], br[1], br[2], br[3]};
    for (size_t off = 0; off < x.size(); off += kChunk) {
        const uint32_t cn = (uint32_t)std::min<size_t>(kChunk, x.size() - off);
        n60::simd::f64x2 in[kChunk];
        for (uint32_t i = 0; i < cn; ++i) in[i] = n60::simd::toDouble(x[off + i], x[off + i]);
        splitChunk(k, sl, sr, sec, apN, nS, true, in, cn, pl, pr);
        for (uint32_t i = 0; i < cn; ++i) {
            const bool ramping = ramp < D;
            if (ramping) ++ramp;
            double out = nS == 4 ? double(bl[3][i]) : 0.0;  // the unity top band
            for (int b = 0; b < 3; ++b) {
                if (ramping) gCur[b] += gInc[b];
                out += gCur[b] * double(bl[b][i]);
            }
            y[off + i] = float(out);
            const double v0 = hpOn ? runBqD(hp, hs, double(bl[0][i])) : double(bl[0][i]);
            const double v[3] = {v0, double(bl[1][i]), double(bl[2][i])};
            for (int b = 0; b < 3; ++b) acc[b] += v[b] * v[b];
            if (++count == D) {
                count = 0;
                for (int b = 0; b < 3; ++b) {
                    const double ms = acc[b] / D;
                    acc[b] = 0.0;
                    msS[b] = std::max(1e-12, ms + cS * (msS[b] - ms));
                    msR[b] = std::max(1e-12, ms + cR * (msR[b] - ms));
                    const double dB = std::max(0.0, 10.0 * std::log10(msS[b] / msR[b]) - (b == 0 ? 2.0 : 1.0));  // dead zone
                    const double xk = double(p[8 + b]) * 0.01 * 2.8 * dB;
                    double g = xk <= 0 ? 0.0 : xk < 3.0 ? xk * xk / 6.0 : xk - 1.5;
                    g = double(p[1]) * std::min(g, double(p[2]));  // Contrast scales the output
                    const double t = std::min(1.0, std::max(0.0, (10.0 * std::log10(msS[b]) + 70.0) / 10.0));
                    g *= t * t * (3.0 - 2.0 * t);
                    G[b] = g + (g > G[b] ? rise : fall) * (G[b] - g);
                    gInc[b] = (std::pow(10.0, G[b] / 20.0) - gCur[b]) / D;
                }
                ramp = 0;
            }
        }
    }
    return y;
}

// Soften (owner, 8 Dec 2026): negative Attacks turns onsets down by up to Range, never touches the sustain, and the ceiling
// still holds. The Q24 floor (never below the input) is the lift's only.
void testSoften(double rate) {
    Rig rig;
    rig.comp = rig.prot = true;
    const Vec x = master(rate, 4.5, 0.5);
    P zero(rate, 0.0f);
    const Lanes r = render(rate, rig, zero.p, {x, x});
    n60_graph *gl = build(rate, rig, zero.p);
    const size_t lat = gl ? n60_graph_latency_frames(gl) : 0;
    if (gl) n60_graph_retire(gl);
    const double base = onsetRatio(r[0], rate, 0.5, lat);
    double fall[2] = {0, 0};
    const float depth[2] = {-0.5f, -1.0f};
    for (int a = 0; a < 2; ++a) {
        P p(rate, 0.0f);
        p.p[0] = depth[a];
        p.p[1] = 0.0f;
        const Lanes y = render(rate, rig, p.p, {x, x});
        fall[a] = base - onsetRatio(y[0], rate, 0.5, lat);
        check(fall[a] <= double(p.p[2]) + 0.05, "soften never above the range", rate, fall[a]);
    }
    check(fall[0] >= 1.0, "soften at -50% turns onsets down by at least 1 dB", rate, fall[0]);
    check(fall[1] >= fall[0] + 0.5, "soften grows with depth", rate, fall[0], fall[1]);
    // The sustain is left alone: a steady tone and its readback.
    const size_t n = size_t(rate * 3.0);
    const Vec t = tone(rate, 1000, 0.316, n);
    P q(rate, 0.0f);
    q.p[0] = -1.0f;
    q.p[1] = 0.0f;
    const Lanes ys = render(rate, Rig{}, q.p, {t, t});
    const Lanes rs = render(rate, Rig{}, zero.p, {t, t});
    const size_t from = size_t(rate * 2.0);
    check(std::fabs(db(rmsOf(ys[0], from, n) / rmsOf(rs[0], from, n))) <= 0.1, "soften leaves a steady tone within 0.1 dB", rate);
    // Readback: the gain change is negative while softening, liftMax stays 0, and nothing exceeds the ceiling.
    n60_graph *g = build(rate, rig, q.p);
    run(g, {x, x});
    n60_restore_readback rb;
    std::memset(&rb, 0, sizeof rb);
    rb.structSize = sizeof rb;
    n60_graph_read_restore(g, kId, &rb);
    check(rb.liftMaxDb[0] <= 0.05f && rb.liftMaxDb[1] <= 0.05f && rb.liftMaxDb[2] <= 0.05f, "soften never reports a lift", rate);
    n60_graph_retire(g);
    // Soften with Contrast together: still inside Range of the input from below (never louder than input + Range).
    P m(rate, 0.0f);
    m.p[0] = -0.5f;
    m.p[1] = 0.5f;
    const Lanes ym = render(rate, rig, m.p, {x, x});
    double worst = 0.0;
    for (size_t i = size_t(rate); i + size_t(0.01 * rate) <= x.size(); i += size_t(0.01 * rate))
        worst = std::max(worst, db(rmsOf(ym[0], i, i + size_t(0.01 * rate)) / rmsOf(r[0], i, i + size_t(0.01 * rate))));
    check(worst <= double(m.p[2]) + 0.5, "soften with contrast stays within the range", rate, worst);
    // E38 G59: a mixed lift-plus-soften setting on a hot master: the ceiling holds on the total, and liftMaxDb reports the lift alone.
    const Vec h = hits(rate, 2.0, 1.0);
    P mx(rate, 0.0f);
    mx.p[0] = -0.5f;
    mx.p[1] = 1.0f;
    const Lanes ymx = render(rate, Rig{}, mx.p, {h, h});
    const Lanes rmx = render(rate, Rig{}, zero.p, {h, h});
    double over = -1.0;
    for (size_t i = 0; i < h.size(); ++i) over = std::max(over, std::fabs(double(ymx[0][i])) - std::max(kC, std::fabs(double(rmx[0][i]))));
    check(over <= 0.0, "lift plus soften keeps no sample above max(C, |r|)", rate, over);
    n60_graph *gm = build(rate, Rig{}, mx.p);
    run(gm, {h, h});
    n60_restore_readback rm;
    std::memset(&rm, 0, sizeof rm);
    rm.structSize = sizeof rm;
    n60_graph_read_restore(gm, kId, &rm);
    check(rm.liftMaxDb[0] + rm.liftMaxDb[1] + rm.liftMaxDb[2] > 0.5f, "lift plus soften reports the lift alone in liftMaxDb", rate, rm.liftMaxDb[0]);
    n60_graph_retire(gm);
}

// Contrast: pink noise stepping between -20 and -14 dBFS RMS every 700 ms.
void testContrast(double rate) {
    const uint32_t L = latencyOf(rate);
    // 7.7 s: the upward edges at 3.5, 4.9 and 6.3 s are measured, once the 1.5 s contrast reference has settled on the
    // alternation (the edges before it measure the reference's start from silence, not the law).
    const size_t n = size_t(rate * 7.7), step = size_t(rate * 0.7), settle = size_t(rate * 2.8);
    Vec x = pink(rate, n, 11);
    for (size_t i = 0; i < n; ++i) x[i] *= float(((i / step) % 2) ? 0.1995 : 0.1);
    P zero(rate, 0.0f);
    const Lanes r = render(rate, Rig{}, zero.p, {x, x});
    auto stepGrowth = [&](const Vec &y) {
        // Output step against the input step at each upward edge (100..300 ms after it, against the 300 ms before).
        double sum = 0.0;
        int c = 0;
        for (size_t e = 2 * step; e + step <= n; e += 2 * step) {
            const size_t s = e - step + L;  // the start of a loud segment (odd index)
            if (((s - L) / step) % 2 == 0) continue;
            if (s < settle) continue;
            const double after = db(rmsOf(y, s + size_t(0.1 * rate), s + size_t(0.3 * rate)) / rmsOf(r[0], s + size_t(0.1 * rate), s + size_t(0.3 * rate)));
            const double before = db(rmsOf(y, s - size_t(0.3 * rate), s) / rmsOf(r[0], s - size_t(0.3 * rate), s));
            sum += after - before;
            ++c;
        }
        return c ? sum / c : 0.0;
    };
    const float amounts[2] = {0.5f, 1.0f};
    const double need[2] = {0.5, 1.0};  // E38 G48: widened from 0.4 / 0.8 (measured 0.55 / 1.14 at the worst rate)
    for (int a = 0; a < 2; ++a) {
        P p(rate, amounts[a], 0.0f);
        const Lanes y = render(rate, Rig{}, p.p, {x, x});
        const double gr = stepGrowth(y[0]);
        check(gr >= need[a], "contrast step grows", rate, amounts[a], gr);
        // E38 G51: the same growth measured from the edge itself (the transients included) stays within Range of the
        // settled growth: no overshoot past the range at the step.
        {
            double worstEdge = -1e9;
            for (size_t e = step; e + step <= n; e += 2 * step) {
                const size_t s = e + L;
                if (s < settle) continue;
                const size_t w = size_t(0.01 * rate);
                for (size_t i = s; i + w <= s + size_t(0.3 * rate); i += w) {
                    const double after = db(rmsOf(y[0], i, i + w) / rmsOf(r[0], i, i + w));
                    const double before = db(rmsOf(y[0], s - size_t(0.3 * rate), s) / rmsOf(r[0], s - size_t(0.3 * rate), s));
                    worstEdge = std::max(worstEdge, after - before);
                }
            }
            check(worstEdge <= double(p.p[2]) + 0.5, "contrast step including the edge stays within the range", rate, amounts[a], worstEdge);
        }
        // The double model: 5 ms levels on a 1 ms grid within 0.2 dB.
        // The gain law has no threshold, so it is compared 20 dB lower (-40 / -34 dBFS), where the safety ceiling cannot
        // act (at -14 dBFS RMS pink peaks reach the -1 dBFS ceiling and the ceiling, not the law, is measured).
        Vec xq = x;
        for (float &v : xq) v *= 0.1f;
        const Lanes yq = render(rate, Rig{}, p.p, {xq, xq});
        const Vec m = contrastModel(rate, p.p, xq);
        double worst = 0.0;
        const size_t w = size_t(0.005 * rate), hop = size_t(0.001 * rate);
        for (size_t i = size_t(0.2 * rate); i + w + L <= n; i += hop) {
            const double lm = rmsOf(m, i, i + w);
            if (lm > 1e-4) {
                const double e = std::fabs(db(rmsOf(yq[0], i + L, i + L + w) / lm));
                worst = std::max(worst, e);
            }
        }
        check(worst <= 0.2, "contrast matches the double model within 0.2 dB", rate, amounts[a], worst);
    }
    P punchOnly(rate, 1.0f, 1.0f);
    const Lanes yp = render(rate, Rig{}, punchOnly.p, {x, x});
    const double gp = stepGrowth(yp[0]);
    check(std::fabs(gp) <= 0.3, "punch only leaves the contrast step within 0.3 dB", rate, gp);
}

// Least-squares residual of y against a sine of known frequency (with DC), in dB relative to the fit.
double residualDb(const Vec &y, double rate, double f, size_t from, size_t to) {
    double ss = 0, cc = 0, sc = 0, ys = 0, yc = 0;
    for (size_t i = from; i < to; ++i) {
        const double s = std::sin(2 * kPi * f * double(i) / rate), c = std::cos(2 * kPi * f * double(i) / rate);
        ss += s * s; cc += c * c; sc += s * c; ys += y[i] * s; yc += y[i] * c;
    }
    const double det = ss * cc - sc * sc;
    const double a = (ys * cc - yc * sc) / det, b = (yc * ss - ys * sc) / det;
    double e = 0.0, p = 0.0;
    for (size_t i = from; i < to; ++i) {
        const double fit = a * std::sin(2 * kPi * f * double(i) / rate) + b * std::cos(2 * kPi * f * double(i) / rate);
        e += (y[i] - fit) * (y[i] - fit);
        p += fit * fit;
    }
    return 10.0 * std::log10(std::max(e, 1e-300) / p);
}

// Steady tones: no lift, no ripple, no distortion.
void testSteady(double rate) {
    // The contrast reference (1.5 s window) settles from the start of the tone; measured from 6 s on.
    const size_t n = size_t(rate * 7.0), from = size_t(rate * 6.0);
    P p(rate, 0.5f, 0.5f), zero(rate, 0.0f);
    p.p[0] = 0.25f;  // the product defaults: Attacks 25%, Contrast 25%
    p.p[1] = 0.25f;
    const double fs[] = {1000, 0};
    for (double f : fs) {
        Vec x = f > 0 ? tone(rate, f, 0.316, n) : pink(rate, n, 21);
        if (f == 0) for (float &v : x) v *= 0.1f;
        const Lanes y = render(rate, Rig{}, p.p, {x, x});
        const Lanes r = render(rate, Rig{}, zero.p, {x, x});
        double lo = 1e9, hi = -1e9;
        for (size_t i = from; i + size_t(0.1 * rate) <= n; i += size_t(0.05 * rate)) {
            const double l = db(rmsOf(y[0], i, i + size_t(0.1 * rate)) / rmsOf(r[0], i, i + size_t(0.1 * rate)));
            lo = std::min(lo, l);
            hi = std::max(hi, l);
        }
        // The 1 dB dead zone keeps stationary pink noise's own level fluctuations below the knee (G36).
        check(lo >= -0.2 && hi <= 0.2, "steady lift 0 +/- 0.2 dB (product defaults, E38 G57)", rate, lo, hi);
        check(hi - lo <= 0.2, "steady ripple at most 0.2 dB at the product defaults (E38 G57)", rate, f, hi - lo);
        if (f == 0) continue;
        const double thd = residualDb(y[0], rate, f, from, n);
        check(thd <= -80.0, "steady tone THD+N below -80 dB", rate, f, thd);
    }
    // 40 Hz with the detector high-pass at 100 Hz: modulation sidebands below -70 dB.
    const Vec x = tone(rate, 40, 0.3, n);
    const Lanes y = render(rate, Rig{}, p.p, {x, x});
    const double sb = residualDb(y[0], rate, 40, from, n);
    check(sb <= -70.0, "40 Hz sidebands below -70 dB", rate, sb);
}

// Floor, link and the excluded lane.
void testFloorLinkLfe(double rate) {
    P p(rate, 1.0f, 0.5f);
    // Below -70 dBFS band level the lift eases to 0.
    {
        const Vec x = hits(rate, 2.0, 0.0001);  // about -86 dBFS peaks
        n60_graph *g = build(rate, Rig{}, p.p);
        run(g, {x, x});
        n60_restore_readback rb;
        std::memset(&rb, 0, sizeof rb);
        rb.structSize = sizeof rb;
        n60_graph_read_restore(g, kId, &rb);
        const float m = std::max(rb.liftMaxDb[0], std::max(rb.liftMaxDb[1], rb.liftMaxDb[2]));
        check(m <= 0.05f, "no lift below the -70 dBFS floor", rate, m);
        n60_graph_retire(g);
    }
    // Quiet hits after silence (peaks about -54 dBFS, band levels inside the -70..-60 dB ease) leave rest and are lifted:
    // the rest test waits for the 50 ms level to build after a wake (hysteresis), so they do not fall back to rest.
    {
        const size_t sil = size_t(rate * 0.5);
        const Vec h = hits(rate, 2.0, 0.002);
        Vec x(sil + h.size(), 0.0f);
        std::copy(h.begin(), h.end(), x.begin() + long(sil));
        n60_graph *g = build(rate, Rig{}, p.p);
        run(g, {x, x});
        n60_restore_readback rb;
        std::memset(&rb, 0, sizeof rb);
        rb.structSize = sizeof rb;
        n60_graph_read_restore(g, kId, &rb);
        const float m = std::max(rb.liftMaxDb[0], std::max(rb.liftMaxDb[1], rb.liftMaxDb[2]));
        check(m >= 0.1f, "quiet hits after silence leave rest and are lifted", rate, m);
        n60_graph_retire(g);
    }
    // Link: hits on lane 0, a steady tone on lane 1.
    const size_t n = size_t(rate * 2.0);
    const Vec h = hits(rate, 2.0, 0.3), s = tone(rate, 1000, 0.1, n);
    P zero(rate, 0.0f);
    const Lanes r = render(rate, Rig{}, zero.p, {h, s});
    auto liftOn1 = [&](float link) {
        P q(rate, 1.0f, 1.0f);
        q.p[7] = link;
        const Lanes y = render(rate, Rig{}, q.p, {h, s});
        double m = 0.0;
        const size_t w = size_t(0.005 * rate);
        for (size_t i = size_t(rate * 0.5); i + w <= n; i += w) m = std::max(m, std::fabs(db(rmsOf(y[1], i, i + w) / rmsOf(r[1], i, i + w))));
        return m;
    };
    const double linked = liftOn1(100.0f), apart = liftOn1(0.0f);
    check(linked >= 1.0, "link 100% lifts the steady lane with the hits", rate, linked);
    check(apart <= 0.1, "link 0% leaves the steady lane", rate, apart);
    // Excluded lane (LFE, lane 2): its hits drive nothing; it takes the group's gain.
    Rig three;
    three.lanes = 3;
    three.mask = 7;
    P e(rate, 1.0f, 1.0f);
    e.p[13] = 3.0f;
    const Lanes r3 = render(rate, three, zero.p, {s, s, h});
    const Lanes y3 = render(rate, three, e.p, {s, s, h});
    double m0 = 0.0;
    const size_t w = size_t(0.005 * rate);
    for (size_t i = size_t(rate * 0.5); i + w <= n; i += w) m0 = std::max(m0, std::fabs(db(rmsOf(y3[0], i, i + w) / rmsOf(r3[0], i, i + w))));
    check(m0 <= 0.1, "an excluded lane's hits drive no lift", rate, m0);
    const Lanes r4 = render(rate, three, zero.p, {h, s, s});
    const Lanes y4 = render(rate, three, e.p, {h, s, s});
    double m2 = 0.0;
    for (size_t i = size_t(rate * 0.5); i + w <= n; i += w) m2 = std::max(m2, std::fabs(db(rmsOf(y4[2], i, i + w) / rmsOf(r4[2], i, i + w))));
    check(m2 >= 1.0, "the excluded lane takes the group's lift", rate, m2);
    n60_status st = N60_STATUS_OK;
    P bad(rate);
    bad.p[13] = 4.0f;
    check(build(rate, three, bad.p, &st) == nullptr && st == N60_STATUS_BAD_ARGUMENT, "excluded lane outside the mask is refused", rate, st);
}

// Lift trajectory on a 1 ms grid (1 ms RMS of y against r), for the rate comparison.
std::vector<double> trajectory(double rate) {
    P p(rate, 1.0f, 0.5f), zero(rate, 0.0f);
    const Vec x = hits(rate, 1.5, 0.3);
    const Lanes y = render(rate, Rig{}, p.p, {x, x});
    const Lanes r = render(rate, Rig{}, zero.p, {x, x});
    std::vector<double> t;
    const uint32_t L = latencyOf(rate);
    for (int ms = 300; ms < 1490; ++ms) {
        const size_t a = size_t(std::lround(ms * 1e-3 * rate)) + L, b = size_t(std::lround((ms + 1) * 1e-3 * rate)) + L;
        const double rr = rmsOf(r[0], a, b);
        t.push_back(rr > 1e-3 ? db(rmsOf(y[0], a, b) / rr) : 1e9);
    }
    return t;
}
std::vector<double> gRef48;

// Corners: a tone at each corner with that corner's upper band muted and the lower lifted shows the band fractions; the
// ratio of lift at the corner to lift one octave below must match 48 kHz to the equivalent of 2% in frequency.
void testRates(double rate) {
    const std::vector<double> t = trajectory(rate);
    double worst = 0.0;
    for (size_t i = 0; i < t.size() && i < gRef48.size(); ++i) {
        if (t[i] < 1e8 && gRef48[i] < 1e8) worst = std::max(worst, std::fabs(t[i] - gRef48[i]));
    }
    check(worst <= 0.2, "lift trajectory matches 48 kHz within 0.2 dB on a 1 ms grid", rate, worst);
}

// Corner and detector high-pass placement: the stage's band split and high-pass are designed at the nominal frequency at
// every rate. Probe: a tone at the corner gives each adjoining band half the amplitude (LR4: -6.02 dB, in phase), so with
// only the upper band lifted by a steady contrast lift g the corner shows (1 + g) / 2; 2% in frequency moves the fraction
// by about 0.17 dB, so a match with the model of the split within 0.05 dB places the corner within 2%.
double cornerFraction(double rate, double f, const float *p) {
    using namespace n60::bsplit;
    XCoef k;
    uint32_t sec[kMaxCorners] = {}, apN[kMaxCorners] = {};
    designCorner(k, sec[0], apN[0], false, rate, 0, p[11]);
    designCorner(k, sec[1], apN[1], false, rate, 1, p[12]);
    LaneState sl, sr;
    std::memset(&sl, 0, sizeof sl);
    std::memset(&sr, 0, sizeof sr);
    const size_t n = size_t(rate * 0.5);
    const Vec x = tone(rate, f, 0.25, n);
    Vec band[3];
    for (auto &b : band) b.assign(n, 0.0f);
    float bl[3][kChunk], br[3][kChunk];
    float *pl[3] = {bl[0], bl[1], bl[2]}, *pr[3] = {br[0], br[1], br[2]};
    for (size_t off = 0; off < n; off += kChunk) {
        const uint32_t cn = (uint32_t)std::min<size_t>(kChunk, n - off);
        n60::simd::f64x2 in[kChunk];
        for (uint32_t i = 0; i < cn; ++i) in[i] = n60::simd::toDouble(x[off + i], x[off + i]);
        splitChunk(k, sl, sr, sec, apN, 3, true, in, cn, pl, pr);
        for (int b = 0; b < 3; ++b) std::memcpy(band[b].data() + off, bl[b], cn * sizeof(float));
    }
    return rmsOf(band[2], n / 2, n) / rmsOf(x, n / 2, n);
}
void testCorners(double rate) {
    P p(rate);
    // At the corner the upper band holds half the amplitude; at 1.02 x the corner it would hold about 0.51.
    const double h = cornerFraction(rate, p.p[12], p.p);
    check(std::fabs(db(h) + 6.0206) <= 0.05, "upper corner at its nominal frequency (2%)", rate, db(h));
    // The detector high-pass: the stage's 40 Hz sidebands (testSteady) bound its effect; here its -3 dB point is checked on
    // the design the stage uses (RBJ, Q 1/sqrt 2) at this rate.
    n60::bsplit::Bq hp;
    n60::bsplit::designBq(true, rate, 100.0, n60::bsplit::kQ, hp);
    const double w = 2 * kPi * 100.0 / rate;
    const double re = hp.b0 + hp.b1 * std::cos(w) + hp.b2 * std::cos(2 * w), im = -(hp.b1 * std::sin(w) + hp.b2 * std::sin(2 * w));
    const double dr = 1 + hp.a1 * std::cos(w) + hp.a2 * std::cos(2 * w), di = -(hp.a1 * std::sin(w) + hp.a2 * std::sin(2 * w));
    const double mag = std::sqrt((re * re + im * im) / (dr * dr + di * di));
    check(std::fabs(db(mag) + 3.0103) <= 0.15, "detector high-pass -3 dB at 100 Hz (2%)", rate, db(mag));
}

// Live edits: a DC step (DC is all low band with the high-pass off, so y / r is the low band's gain per sample) gives a
// long contrast lift; amount, range, character, band amount and corner edits during it move the gain by at most 0.01 dB per
// sample.
void testLive(double rate) {
    P p(rate, 1.0f, 0.0f);
    p.p[6] = 0.0f;
    p.p[5] = 5.0f;
    const size_t n = size_t(rate * 2.0);
    Vec x(n);
    for (size_t i = 0; i < n; ++i) x[i] = i < size_t(rate * 0.2) ? 0.02f : 0.2f;
    const size_t e = size_t(rate * 0.6);
    const std::vector<Post> posts = {{e, 0, 0.3f},
                                     {e + size_t(rate * 0.2), 2, 3.0f},
                                     {e + size_t(rate * 0.4), 10, 0.0f},
                                     {e + size_t(rate * 0.5), 8, 150.0f},
                                     {e + size_t(rate * 0.6), 11, 200.0f},
                                     {e + size_t(rate * 0.6) + 480, 11, 240.0f},
                                     {e + size_t(rate * 0.7), 0, 1.0f},
                                     {e + size_t(rate * 0.8), 1, 0.5f}};
    n60_graph *g = build(rate, Rig{}, p.p);
    if (!g) { check(false, "build live", rate); return; }
    Lanes in = {x, x};
    const Lanes y = run(g, in, 480, posts);
    // The reference: the all-pass with the same corner edit (its filters' own settling cancels in y / r).
    P z(rate, 0.0f);
    z.p[6] = 0.0f;
    // The second corner post is one block later: inside the first one's 5 ms crossfade above 96 kHz, so it waits for it.
    const Lanes r = render(rate, Rig{}, z.p, in, {{e + size_t(rate * 0.6), 11, 200.0f}, {e + size_t(rate * 0.6) + 480, 11, 240.0f}});
    double worst = 0.0, peak = 0.0;
    const uint32_t L = latencyOf(rate);
    for (size_t i = size_t(rate * 0.3) + L; i < n; ++i) {
        const double a = db(double(y[0][i]) / double(r[0][i])), b = db(double(y[0][i - 1]) / double(r[0][i - 1]));
        worst = std::max(worst, std::fabs(a - b));
        peak = std::max(peak, a);
    }
    check(peak >= 3.0, "the DC step lifts the low band", rate, peak);
    check(worst <= 0.01, "live edits move the gain at most 0.01 dB per sample", rate, worst);
    n60_graph_retire(g);
}

// Zero allocation across processing and live edits (the graph's own process path is counted).
void testAlloc(double rate) {
    P p(rate, 1.0f, 0.5f);
    n60_graph *g = build(rate, Rig{}, p.p);
    if (!g) return;
    const Vec x = hits(rate, 1.0, 0.5);
    Lanes out(2, Vec(x.size()));
    std::vector<Post> posts = {{size_t(rate * 0.3), 0, 0.2f}, {size_t(rate * 0.4), 11, 150.0f}, {size_t(rate * 0.5), 6, 0.0f}};
    const n60_param_record recs[3] = {{kId, 0, 0.2f, 0}, {kId, 11, 150.0f, 0}, {kId, 6, 0.0f, 0}};
    const float *ip[2] = {x.data(), x.data()};
    float *op[2] = {out[0].data(), out[1].data()};
    allocs = 0;
    armed = true;
    for (size_t off = 0; off + 480 <= x.size(); off += 480) {
        if (off / 480 == 100) n60_graph_post_params(g, recs, 3);
        ip[0] = ip[1] = x.data() + off;
        op[0] = out[0].data() + off;
        op[1] = out[1].data() + off;
        n60_graph_process(g, ip, op, 480);
    }
    armed = false;
    check(allocs.load() == 0, "no allocation while processing and editing", rate, double(allocs.load()));
    n60_graph_retire(g);
}

// Latency, rest reset, carry across a rebuild, bit-identical reruns, and an odd block size.
void testLifecycle(double rate) {
    const uint32_t L = latencyOf(rate);
    P p(rate, 1.0f, 0.5f);
    n60_graph *g = build(rate, Rig{}, p.p);
    check(g && n60_graph_latency_frames(g) == L, "graph latency is L", rate, g ? n60_graph_latency_frames(g) : 0, L);
    if (g) n60_graph_retire(g);
    {
        const size_t n = size_t(rate * 0.1), at = 1000;
        Vec x(n, 0.0f);
        x[at] = 0.25f;
        const Lanes y = render(rate, Rig{}, p.p, {x, x});
        size_t first = n;
        for (size_t i = 0; i < n; ++i) if (y[0][i] != 0.0f) { first = i; break; }
        check(first == at + L, "an impulse comes out L frames later", rate, double(first), double(at + L));
    }
    const Vec music = hits(rate, 1.0, 0.4);
    // Rest reset: music, 2 s of silence, then the probe equals a fresh stage's probe.
    {
        const size_t sil = size_t(rate * 2.0) / 480 * 480, m = music.size() / 480 * 480;
        Vec a(m + sil + music.size(), 0.0f);
        std::copy(music.begin(), music.begin() + long(m), a.begin());
        std::copy(music.begin(), music.end(), a.begin() + long(m + sil));
        const Lanes ya = render(rate, Rig{}, p.p, {a, a});
        const Lanes yb = render(rate, Rig{}, p.p, {music, music});
        double worst = 0.0;
        for (size_t i = 0; i < music.size(); ++i) worst = std::max(worst, std::fabs(double(ya[0][m + sil + i]) - double(yb[0][i])));
        check(worst <= 1e-6, "after silence the stage resumes like a fresh one", rate, worst);
    }
    // Reruns are bit-identical; a same-id rebuild mid-signal carries the state (output unchanged).
    {
        const Lanes y1 = render(rate, Rig{}, p.p, {music, music});
        const Lanes y2 = render(rate, Rig{}, p.p, {music, music});
        check(std::memcmp(y1[0].data(), y2[0].data(), music.size() * 4) == 0, "reruns are bit-identical", rate);
        n60_graph *h = build(rate, Rig{}, p.p);
        if (h) {
            n60_rebuild_options o;
            std::memset(&o, 0, sizeof o);
            o.structSize = sizeof o;
            o.fadeMs = 0.0f;
            n60_graph_set_rebuild_options(h, &o);
            Lanes y3(2, Vec(music.size()));
            const size_t half = (music.size() / 2) / 480 * 480;
            for (size_t off = 0; off < music.size(); off += 480) {
                if (off == half) {
                    n60_stage_desc s[3];
                    const n60_graph_desc d = descOf(rate, Rig{}, p.p, s);
                    check(n60_graph_publish(h, &d) == N60_STATUS_OK, "publish", rate);
                }
                const uint32_t c = (uint32_t)std::min<size_t>(480, music.size() - off);
                const float *ip[2] = {music.data() + off, music.data() + off};
                float *op[2] = {y3[0].data() + off, y3[1].data() + off};
                n60_graph_process(h, ip, op, c);
            }
            double worst = 0.0;
            for (size_t i = 0; i < music.size(); ++i) worst = std::max(worst, std::fabs(double(y3[0][i]) - double(y1[0][i])));
            check(worst <= 1e-6, "a same-id rebuild carries the running state", rate, worst);
            n60_graph_retire(h);
        }
        Rig odd;
        odd.block = 37;
        const Lanes y4 = render(rate, odd, p.p, {music, music});
        double worst = 0.0;
        for (size_t i = 0; i < music.size(); ++i) worst = std::max(worst, std::fabs(double(y4[0][i]) - double(y1[0][i])));
        check(worst <= 1e-6, "block size does not change the output", rate, worst);
    }
}

void testValidation() {
    const double rate = 48000;
    n60_restore_settings s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    n60_restore_default_settings(&s);
    check(s.attacks == 0.25f && s.contrast == 0.25f && s.rangeDb == 6.0f && s.cornerHz[0] == 120.0f && s.cornerHz[1] == 3500.0f, "defaults", rate);
    float p[N60_RESTORE_PARAM_COUNT];
    s.cornerHz[1] = 150.0f;
    check(n60_restore_build_params(&s, rate, p, N60_RESTORE_PARAM_COUNT, nullptr) == N60_STATUS_BAD_ARGUMENT, "corners half an octave apart", rate);
    n60_restore_default_settings(&s);
    s.structSize = 4;
    check(n60_restore_build_params(&s, rate, p, N60_RESTORE_PARAM_COUNT, nullptr) == N60_STATUS_ABI_MISMATCH, "short settings", rate);
    n60_restore_default_settings(&s);
    s.structSize = sizeof s;
    check(n60_restore_build_params(&s, rate, p, 13, nullptr) == N60_STATUS_BAD_ARGUMENT, "capacity", rate);
    s.cornerHz[1] = 7500.0f;
    check(n60_restore_build_params(&s, rate, p, N60_RESTORE_PARAM_COUNT, nullptr) == N60_STATUS_BAD_ARGUMENT, "upper corner at most 7 kHz (below the unity top band)", rate);
    n60_restore_default_settings(&s);
    s.rangeDb = 13.0f;
    check(n60_restore_build_params(&s, rate, p, N60_RESTORE_PARAM_COUNT, nullptr) == N60_STATUS_BAD_ARGUMENT, "range limit", rate);
    // Live edit of the excluded lane is refused; a band amount edit is accepted.
    P q(rate);
    n60_graph *g = build(rate, Rig{}, q.p);
    n60_param_record bad{kId, 13, 1.0f, 0}, good{kId, 9, 120.0f, 0};
    check(g && n60_graph_post_params(g, &bad, 1) != N60_STATUS_OK, "excluded lane is not live", rate);
    check(g && n60_graph_post_params(g, &good, 1) == N60_STATUS_OK, "band amount is live", rate);
    // A live corner edit keeps the corners ascending by half an octave against the other corner.
    n60_param_record lowUp{kId, 11, 5000.0f, 0}, highDown{kId, 12, 130.0f, 0}, okCorner{kId, 11, 200.0f, 0};
    check(g && n60_graph_post_params(g, &lowUp, 1) != N60_STATUS_OK, "live low corner above the high one refused", rate);
    check(g && n60_graph_post_params(g, &highDown, 1) != N60_STATUS_OK, "live high corner under half an octave refused", rate);
    check(g && n60_graph_post_params(g, &okCorner, 1) == N60_STATUS_OK, "live corner in order accepted", rate);
    if (g) n60_graph_retire(g);
    // Lanes come from the mask only.
    n60_status st = N60_STATUS_OK;
    Rig none;
    none.mask = 0;
    check(build(rate, none, q.p, &st) == nullptr && st != N60_STATUS_OK, "mask required", rate, st);
}
}  // namespace

int main() {
    testValidation();
    gRef48 = trajectory(48000);
    const char *only = std::getenv("N60_RESTORE_RATE");  // debugging: one rate
    for (double rate : kRates) {
        if (only && std::atof(only) != rate) continue;
        testGolden(rate);
        testSplit(rate);
        testCeiling(rate);
        testPunch(rate);
        testSoften(rate);
        testContrast(rate);
        testSteady(rate);
        testFloorLinkLfe(rate);
        testRates(rate);
        testCorners(rate);
        testLive(rate);
        testAlloc(rate);
        testLifecycle(rate);
        std::printf("rate %.0f done (%d failures so far)\n", rate, failures);
    }
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("dynamics restore: all checks passed\n");
    return 0;
}
