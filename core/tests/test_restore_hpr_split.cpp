// E38 S17 (docs/epics/E38.md, I7b): the harmonic / percussive / residual separator (core/src/restore_hpr) at the eight standard
// rates. h + p + r equals the delayed input to float rounding, the split puts tones in h, hits in p and noise in r, the
// component energies agree across each rate family, the output is bit-identical for every block size, the median helpers
// match a sort-based reference, and nothing allocates in process.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <new>
#include <vector>

#include "median.hpp"
#include "restore_hpr/separator.hpp"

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

using n60::restore_hpr::Config;
using n60::restore_hpr::Separator;

namespace {
int failures = 0;
void check(bool ok, const char *what, double rate, double a = 0, double b = 0) {
    if (!ok) {
        std::fprintf(stderr, "FAIL %s at %.0f (%g, %g)\n", what, rate, a, b);
        ++failures;
    }
}
using Vec = std::vector<float>;
using Lanes = std::vector<Vec>;
constexpr double kPi = 3.14159265358979323846;
const double kRates[8] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

struct Rng {
    uint32_t s;
    explicit Rng(uint32_t seed) : s(seed * 2654435761u + 12345u) {}
    double next() {  // uniform in [-1, 1)
        s = s * 1664525u + 1013904223u;
        return (static_cast<int32_t>(s >> 8) / 8388608.0) - 1.0;
    }
};
Vec white(size_t n, uint32_t seed, double rms) {
    Rng g(seed);
    Vec v(n);
    for (auto &x : v) x = static_cast<float>(rms * std::sqrt(3.0) * g.next());
    return v;
}
Vec pink(size_t n, uint32_t seed, double rms) {  // Paul Kellet's economy filter
    Rng g(seed);
    double b0 = 0, b1 = 0, b2 = 0;
    Vec v(n);
    double e = 0;
    for (size_t i = 0; i < n; ++i) {
        const double w = g.next();
        b0 = 0.99765 * b0 + w * 0.0990460;
        b1 = 0.96300 * b1 + w * 0.2965164;
        b2 = 0.57000 * b2 + w * 1.0526913;
        v[i] = static_cast<float>(b0 + b1 + b2 + w * 0.1848);
        e += double(v[i]) * v[i];
    }
    const double k = rms / std::sqrt(e / double(n));
    for (auto &x : v) x = static_cast<float>(x * k);
    return v;
}
Vec tones(double rate, size_t n, const std::vector<double> &hz, double amp) {
    Vec v(n, 0.0f);
    for (double f : hz)
        for (size_t i = 0; i < n; ++i) v[i] += static_cast<float>(amp * std::sin(2 * kPi * f * double(i) / rate));
    return v;
}
// Synthetic drum hits every `period` s: a white-noise burst (0.2 ms attack, 1 ms exponential decay) and a weak 200 Hz sine.
Vec hits(double rate, size_t n, double period, double amp, uint32_t seed) {
    const Vec nz = white(n, seed, 1.0);
    Vec v(n);
    for (size_t i = 0; i < n; ++i) {
        const double th = std::fmod(double(i) / rate, period);
        const double env = std::min(1.0, th / 0.0002) * std::exp(-th / 0.001);
        v[i] = static_cast<float>(amp * env * (0.7 * nz[i] + 0.15 * std::sin(2 * kPi * 200.0 * th)));
    }
    return v;
}
// The S13 synthetic master (test_dynamics_restore.cpp): a 1 kHz and pink-noise hit every 500 ms (1 ms attack, 200 ms decay
// to -60 dB) over a steady pink bed 24 dB below the hit's peak.
Vec master(double rate, size_t n, double amp, uint32_t seed) {
    const Vec hp = pink(n, seed, 0.25), bed = pink(n, seed + 1, 0.25);
    Vec v(n);
    for (size_t i = 0; i < n; ++i) {
        const double th = std::fmod(double(i) / rate, 0.5);
        const double env = std::min(1.0, th / 0.001) * std::exp(-th * 6.907755 / 0.2);
        v[i] = static_cast<float>(amp * (env * (0.6 * std::sin(2 * kPi * 1000 * th) + hp[i]) + 0.063 * bed[i]));
    }
    return v;
}
Vec sum(const Vec &a, const Vec &b) {
    Vec v(a.size());
    for (size_t i = 0; i < v.size(); ++i) v[i] = a[i] + b[i];
    return v;
}

struct Result {
    Lanes xd, h, p, r;
};

// Runs the separator over `in` (one Vec per lane) in blocks of `block` samples (0 = one block). The object lives on the heap.
Result run(double rate, const Lanes &in, uint32_t excluded, float link, uint32_t block, size_t extra = 0) {
    Config cfg;
    cfg.sampleRate = rate;
    cfg.lanes = static_cast<uint32_t>(in.size());
    cfg.excludedLane = excluded;
    const size_t floats = Separator::arenaFloats(cfg);
    std::unique_ptr<float[]> arena(new float[floats + 4]);
    float *aligned = reinterpret_cast<float *>((reinterpret_cast<uintptr_t>(arena.get()) + 15) & ~uintptr_t(15));
    std::unique_ptr<Separator> sep(new Separator());
    if (!sep->init(cfg, aligned, floats)) {
        check(false, "init", rate);
        return {};
    }
    sep->setLink(link);
    const size_t n = in[0].size() + extra;
    Result o;
    o.xd.assign(in.size(), Vec(n)), o.h = o.p = o.r = o.xd;
    Lanes padded = in;
    for (auto &v : padded) v.resize(n, 0.0f);
    std::vector<const float *> ip(in.size());
    std::vector<float *> xp(in.size()), hp(in.size()), pp(in.size()), rp(in.size());
    const size_t b = block == 0 ? n : block;
    for (size_t pos = 0; pos < n; pos += b) {
        const uint32_t m = static_cast<uint32_t>(std::min(b, n - pos));
        for (size_t c = 0; c < in.size(); ++c) {
            ip[c] = padded[c].data() + pos;
            xp[c] = o.xd[c].data() + pos;
            hp[c] = o.h[c].data() + pos;
            pp[c] = o.p[c].data() + pos;
            rp[c] = o.r[c].data() + pos;
        }
        sep->process(ip.data(), xp.data(), hp.data(), pp.data(), rp.data(), m);
    }
    return o;
}

double energy(const Vec &v, size_t a, size_t b) {
    double e = 0;
    for (size_t i = a; i < b; ++i) e += double(v[i]) * v[i];
    return e;
}
double dot(const Vec &x, const Vec &y, size_t a, size_t b, size_t shiftX = 0) {
    double e = 0;
    for (size_t i = a; i < b; ++i) e += double(x[i]) * y[i - shiftX];
    return e;
}
double db(double x) { return 10.0 * std::log10(std::max(x, 1e-30)); }

// ---------------------------------------------------------------------------------------------------------------------
void testMedians() {
    Rng g(7);
    // medianFixed against a sort.
    for (int t = 0; t < 200; ++t) {
        float v7[7], v5[5];
        for (auto &x : v7) x = float(g.next());
        for (auto &x : v5) x = float(g.next());
        float s7[7], s5[5];
        std::memcpy(s7, v7, sizeof v7);
        std::memcpy(s5, v5, sizeof v5);
        std::sort(s7, s7 + 7);
        std::sort(s5, s5 + 5);
        check(n60::medianFixed<7>(v7) == s7[3], "median7", 0);
        check(n60::medianFixed<5>(v5) == s5[2], "median5", 0);
    }
    // slidingMedian against a sort of the edge-replicated window, whole range and slices, with ties.
    for (uint32_t half : {1u, 4u, 21u}) {
        for (uint32_t count : {5u, 40u, 200u}) {
            std::vector<float> in(count);
            for (auto &x : in) x = float(std::floor(g.next() * 6.0)) * 0.25f;  // many ties
            std::vector<float> ref(count), got(count, -99.0f), win(2 * half + 1);
            for (uint32_t k = 0; k < count; ++k) {
                std::vector<float> w;
                for (int j = -int(half); j <= int(half); ++j) w.push_back(in[std::clamp<int>(int(k) + j, 0, int(count) - 1)]);
                std::sort(w.begin(), w.end());
                ref[k] = w[half];
            }
            n60::slidingMedian(in.data(), count, half, 0, count, got.data(), win.data());
            check(got == ref, "slidingMedian whole", half, count);
            std::fill(got.begin(), got.end(), -99.0f);
            const uint32_t cut = count / 3;
            n60::slidingMedian(in.data(), count, half, 0, cut, got.data(), win.data());
            n60::slidingMedian(in.data(), count, half, cut, count, got.data(), win.data());
            check(got == ref, "slidingMedian slices", half, count);
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// h + p + r = x_d within 1e-6 FS, and x_d is the input delayed by the reported latency, bit for bit.
void testIdentity(double rate) {
    const size_t n = size_t(rate * 2.2);
    const uint32_t L = Separator::latencyFor(rate);
    struct Case {
        const char *name;
        Vec x;
    };
    std::vector<Case> cases;
    cases.push_back({"noise", white(n, 1, 0.3)});
    cases.push_back({"tones", tones(rate, n, {110.0, 440.0, 1000.0, 3500.0, 9000.0}, 0.15)});
    Vec clicks(n, 0.0f);
    for (size_t i = size_t(rate * 0.1); i < n; i += size_t(rate * 0.137)) clicks[i] = 0.9f;
    cases.push_back({"clicks", clicks});
    cases.push_back({"master", master(rate, n, 0.5, 11)});
    for (const Case &c : cases) {
        const Result o = run(rate, {c.x}, 0, 1.0f, 0);
        double worst = 0, delayWorst = 0;
        for (size_t i = 0; i < n; ++i) {
            worst = std::max(worst, std::fabs(double(o.h[0][i]) + o.p[0][i] + o.r[0][i] - o.xd[0][i]));
            const float want = i >= L ? c.x[i - L] : 0.0f;
            delayWorst = std::max(delayWorst, std::fabs(double(o.xd[0][i]) - want));
        }
        if (worst > 1e-6) std::fprintf(stderr, "%s: identity error %g\n", c.name, worst);
        check(worst <= 1e-6, "h+p+r = x_d", rate, worst);
        check(delayWorst == 0.0, "x_d is the delayed input", rate, delayWorst);
    }
    // Unlinked (per-lane medians) on two different lanes: the identity holds per lane.
    const Result o = run(rate, {white(n, 2, 0.2), master(rate, n, 0.5, 3)}, 0, 0.4f, 0);
    double worst = 0;
    for (size_t c = 0; c < 2; ++c)
        for (size_t i = 0; i < n; ++i) worst = std::max(worst, std::fabs(double(o.h[c][i]) + o.p[c][i] + o.r[c][i] - o.xd[c][i]));
    check(worst <= 1e-6, "h+p+r = x_d, link 40%", rate, worst);
}

// ---------------------------------------------------------------------------------------------------------------------
// The mix: stationary tones (h), drum hits (p), -40 dBFS white noise (r). A source's share in a component is
// <component, source delayed> / <source, source>; the sources are uncorrelated, so the shares of a source sum to about 1.
struct Shares {
    double tonesH, hitsP, noiseR;
    double eh, ep, er;  // component power per sample over the measured span
};
Shares measureMix(double rate, bool print) {
    const size_t n = size_t(rate * 4.0);
    const uint32_t L = Separator::latencyFor(rate);
    const Vec tn = tones(rate, n, {220.0, 440.0, 880.0, 1760.0, 3520.0}, 0.08);
    const Vec ht = hits(rate, n, 0.3, 0.5, 21);
    const Vec nz = white(n, 22, 0.01);  // -40 dBFS rms
    const Vec x = sum(sum(tn, ht), nz);
    const Result o = run(rate, {x}, 0, 1.0f, 0);
    const size_t a = size_t(rate * 1.0), b = n;
    auto share = [&](const Vec &comp, const Vec &src) {
        // comp[i] is aligned with src[i - L].
        double num = 0, den = 0;
        for (size_t i = a; i < b; ++i) {
            num += double(comp[i]) * src[i - L];
            den += double(src[i - L]) * src[i - L];
        }
        return num / den;
    };
    Shares s;
    s.tonesH = share(o.h[0], tn);
    s.hitsP = share(o.p[0], ht);
    s.noiseR = share(o.r[0], nz);
    s.eh = energy(o.h[0], a, b) / double(b - a);
    s.ep = energy(o.p[0], a, b) / double(b - a);
    s.er = energy(o.r[0], a, b) / double(b - a);
    if (print)
        std::printf("split %6.0f Hz: tones in h %.3f  hits in p %.3f  noise in r %.3f  | h %.1f p %.1f r %.1f dB\n", rate, s.tonesH,
                    s.hitsP, s.noiseR, db(s.eh), db(s.ep), db(s.er));
    return s;
}

// Planned floors were 0.90 / 0.75 / 0.60. Achieved at the eight rates (S17, recorded in docs/epics/E38.md Log): tones in h
// 0.998..1.000, hits in p 0.816..0.833, noise in r 0.712..0.718. Thresholds may only rise.
constexpr double kTonesInH = 0.99, kHitsInP = 0.80, kNoiseInR = 0.69;

void testSplit(const Shares *all) {
    for (int i = 0; i < 8; ++i) {
        check(all[i].tonesH >= kTonesInH, "tone energy in h", kRates[i], all[i].tonesH);
        check(all[i].hitsP >= kHitsInP, "hit energy in p", kRates[i], all[i].hitsP);
        check(all[i].noiseR >= kNoiseInR, "noise energy in r", kRates[i], all[i].noiseR);
    }
    // Component energies agree within 1 dB across each rate family.
    for (int f = 0; f < 4; ++f) {
        const Shares &x = all[2 * f], &y = all[2 * f + 1];
        check(std::fabs(db(x.eh) - db(y.eh)) <= 1.0, "h energy across the family", kRates[2 * f], db(x.eh), db(y.eh));
        check(std::fabs(db(x.ep) - db(y.ep)) <= 1.0, "p energy across the family", kRates[2 * f], db(x.ep), db(y.ep));
        check(std::fabs(db(x.er) - db(y.er)) <= 1.0, "r energy across the family", kRates[2 * f], db(x.er), db(y.er));
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Bit-identical output for every block size, with an excluded lane and a link below 100%.
void testBlocks(double rate) {
    const size_t n = size_t(rate * 1.0);
    const Lanes in = {master(rate, n, 0.5, 5), pink(n, 6, 0.1), white(n, 7, 0.2)};
    const Result ref = run(rate, in, 3, 0.6f, 0);
    for (uint32_t block : {16u, 100u, 509u, 1024u, 4096u}) {
        const Result o = run(rate, in, 3, 0.6f, block);
        bool same = true;
        for (size_t c = 0; c < 3; ++c)
            same = same && o.xd[c] == ref.xd[c] && o.h[c] == ref.h[c] && o.p[c] == ref.p[c] && o.r[c] == ref.r[c];
        check(same, "block size changes the output", rate, block);
    }
    // The excluded lane is the input delayed by the latency with h = p = r = 0, and does not move the other lanes.
    const uint32_t L = Separator::latencyFor(rate);
    bool exact = true, zero = true;
    for (size_t i = 0; i < ref.xd[2].size(); ++i) {
        exact = exact && ref.xd[2][i] == (i >= L ? in[2][i - L] : 0.0f);
        zero = zero && ref.h[2][i] == 0.0f && ref.p[2][i] == 0.0f && ref.r[2][i] == 0.0f;
    }
    check(exact, "excluded lane is a pure delay", rate);
    check(zero, "excluded lane has no parts", rate);
    Lanes quiet = in;
    std::fill(quiet[2].begin(), quiet[2].end(), 0.0f);
    const Result q = run(rate, quiet, 3, 0.6f, 0);
    check(q.h[0] == ref.h[0] && q.p[1] == ref.p[1] && q.r[0] == ref.r[0], "excluded lane moves the masks", rate);
}

// Linked (100%) lanes carrying the same signal give the same parts; a reset equals a fresh separator.
void testLinkAndReset(double rate) {
    const size_t n = size_t(rate * 1.2);
    const Vec m = master(rate, n, 0.5, 8);
    const Result o = run(rate, {m, m}, 0, 1.0f, 0);
    check(o.h[0] == o.h[1] && o.p[0] == o.p[1] && o.r[0] == o.r[1], "identical lanes differ", rate);

    Config cfg;
    cfg.sampleRate = rate;
    cfg.lanes = 1;
    const size_t floats = Separator::arenaFloats(cfg);
    std::unique_ptr<float[]> arena(new float[floats + 4]);
    float *al = reinterpret_cast<float *>((reinterpret_cast<uintptr_t>(arena.get()) + 15) & ~uintptr_t(15));
    std::unique_ptr<Separator> sep(new Separator());
    sep->init(cfg, al, floats);
    Vec a(n), b(n), c(n), d(n);
    const float *ip[1] = {m.data()};
    float *hp[1] = {a.data()};
    float *hq[1] = {b.data()};
    sep->process(ip, nullptr, hp, nullptr, nullptr, uint32_t(n));
    sep->reset();
    hp[0] = c.data();
    sep->process(ip, nullptr, hp, nullptr, nullptr, uint32_t(n));
    check(a == c, "reset equals fresh", rate);
    (void)hq;
    (void)d;
}

// The work spreads: in blocks of one stage-B hop the stage-A job list runs once per hop, at most ceil(J / 16) per call.
void testSpread(double rate) {
    Config cfg;
    cfg.sampleRate = rate;
    cfg.lanes = 2;
    const size_t floats = Separator::arenaFloats(cfg);
    std::unique_ptr<float[]> arena(new float[floats + 4]);
    float *al = reinterpret_cast<float *>((reinterpret_cast<uintptr_t>(arena.get()) + 15) & ~uintptr_t(15));
    std::unique_ptr<Separator> sep(new Separator());
    sep->init(cfg, al, floats);
    const uint32_t hop2 = sep->frameLengthB() / 4, J = sep->jobCount();
    const Vec x = white(size_t(hop2) * 16 * 4, 3, 0.1);
    const float *ip[2] = {x.data(), x.data()};
    uint32_t total = 0, worst = 0;
    for (uint32_t call = 0; call < 16 * 4; ++call) {
        const float *in[2] = {ip[0] + size_t(call) * hop2, ip[1] + size_t(call) * hop2};
        sep->process(in, nullptr, nullptr, nullptr, nullptr, hop2);
        if (call >= 16) {  // a whole number of frames after the first
            total += sep->jobsRunLastCall();
            worst = std::max(worst, sep->jobsRunLastCall());
        }
    }
    check(total == 3 * J, "every job runs once per frame", rate, total, 3.0 * J);
    check(worst <= (J + 15) / 16, "jobs per hop", rate, worst, (J + 15) / 16);
}

void testAlloc(double rate) {
    Config cfg;
    cfg.sampleRate = rate;
    cfg.lanes = 3;
    cfg.excludedLane = 3;
    const size_t floats = Separator::arenaFloats(cfg);
    std::unique_ptr<float[]> arena(new float[floats + 4]);
    float *al = reinterpret_cast<float *>((reinterpret_cast<uintptr_t>(arena.get()) + 15) & ~uintptr_t(15));
    std::unique_ptr<Separator> sep(new Separator());
    sep->init(cfg, al, floats);
    const size_t n = size_t(rate * 0.8);
    const Vec x = master(rate, n, 0.5, 1);
    Vec o1(n), o2(n), o3(n), o4(n);
    const float *ip[3] = {x.data(), x.data(), x.data()};
    float *xp[3] = {o1.data(), o2.data(), o3.data()};
    float *hp[3] = {o4.data(), o4.data(), o4.data()};
    allocs = 0;
    armed = true;
    sep->setLink(0.5f);
    sep->process(ip, xp, hp, nullptr, nullptr, uint32_t(n));
    sep->reset();
    sep->process(ip, xp, nullptr, hp, hp, uint32_t(n));
    armed = false;
    check(allocs.load() == 0, "process allocates", rate, double(allocs.load()));
}

void testBadConfigs() {
    Config c;
    c.sampleRate = 4000;
    check(Separator::arenaFloats(c) == 0, "bad rate", 4000);
    c.sampleRate = 48000;
    c.lanes = 0;
    check(Separator::arenaFloats(c) == 0, "no lanes", 48000);
    c.lanes = 65;
    check(Separator::arenaFloats(c) == 0, "too many lanes", 48000);
    c.lanes = 2;
    c.excludedLane = 3;
    check(Separator::arenaFloats(c) == 0, "excluded lane out of range", 48000);
    c.lanes = 1;
    c.excludedLane = 1;
    check(Separator::arenaFloats(c) == 0, "every lane excluded", 48000);
    // Frame sizes per rate family, widths in Hz, and the latency of the design note (5504 at 48 kHz).
    const uint32_t n1[8] = {4096, 4096, 8192, 8192, 16384, 16384, 32768, 32768};
    for (int i = 0; i < 8; ++i) {
        check(Separator::frameLengthA(kRates[i]) == n1[i], "frame length A", kRates[i], Separator::frameLengthA(kRates[i]));
        check(Separator::frameLengthB(kRates[i]) == n1[i] / 16, "frame length B", kRates[i]);
        const uint32_t va = Separator::verticalWidthA(kRates[i]), vb = Separator::verticalWidthB(kRates[i]);
        const double hzA = va * kRates[i] / n1[i], hzB = vb * kRates[i] / (n1[i] / 16.0);
        check(va % 2 == 1 && std::fabs(hzA - 500.0) < 30.0, "stage-A span", kRates[i], hzA);
        check(vb % 2 == 1 && std::fabs(hzB - 1500.0) < 400.0, "stage-B span", kRates[i], hzB);
    }
    check(Separator::latencyFor(48000) == 5504, "latency at 48 kHz", 48000, Separator::latencyFor(48000));
}

}  // namespace

int main() {
    testMedians();
    testBadConfigs();
    Shares all[8];
    for (int i = 0; i < 8; ++i) {
        testIdentity(kRates[i]);
        all[i] = measureMix(kRates[i], true);
        testBlocks(kRates[i]);
        testLinkAndReset(kRates[i]);
        testSpread(kRates[i]);
        testAlloc(kRates[i]);
    }
    testSplit(all);
    if (failures == 0) std::puts("n60core_restore_hpr_split: all checks passed");
    return failures == 0 ? 0 : 1;
}
