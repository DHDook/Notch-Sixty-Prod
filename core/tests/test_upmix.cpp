// E14 S1 and S1b: behavioural tests for the stereo upmixer (n60/upmix.h) at the eight standard rates 44.1 to 384 kHz.
// Signals are seeded multisines (a mono or hard-panned programme) and seeded white noise (an uncorrelated one);
// everything is deterministic. Levels are measured after the statistics and the strength fade-in have settled.
#include "n60/n60.h"
#include "n60/upmix.h"

#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

static int failures = 0;
#define CHECK(cond, msg)                                                       \
    do {                                                                       \
        if (!(cond)) {                                                         \
            std::fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, msg); \
            ++failures;                                                        \
        }                                                                      \
    } while (0)
#define CHECKF(cond, ...)                                                      \
    do {                                                                       \
        if (!(cond)) {                                                         \
            std::fprintf(stderr, "FAIL %s:%d ", __FILE__, __LINE__);           \
            std::fprintf(stderr, __VA_ARGS__);                                 \
            std::fprintf(stderr, "\n");                                        \
            ++failures;                                                        \
        }                                                                      \
    } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;
typedef std::vector<float> Buf;

static uint32_t rngState = 1;
static uint32_t rnd() {
    rngState ^= rngState << 13;
    rngState ^= rngState >> 17;
    rngState ^= rngState << 5;
    return rngState;
}
static double uni() { return (rnd() >> 8) / 16777216.0; }

// Roughly Gaussian white noise of the given RMS.
static Buf noise(uint32_t seed, uint32_t n, double rms) {
    rngState = seed * 2654435761u + 7u;
    Buf b(n);
    for (uint32_t i = 0; i < n; ++i) {
        const double g = (uni() + uni() + uni() + uni() - 2.0) * std::sqrt(3.0);  // unit variance
        b[i] = static_cast<float>(g * rms);
    }
    return b;
}

// Twelve sines between 200 Hz and 12 kHz with seeded phases, RMS about `rms`.
static Buf multisine(uint32_t seed, double rate, uint32_t n, double rms) {
    rngState = seed * 2654435761u + 3u;
    double f[12], ph[12];
    for (int k = 0; k < 12; ++k) {
        f[k] = 200.0 * std::pow(60.0, (k + uni() * 0.6) / 12.0);
        ph[k] = 2.0 * kPi * uni();
    }
    Buf b(n);
    const double amp = rms * std::sqrt(2.0 / 12.0);
    for (uint32_t i = 0; i < n; ++i) {
        double v = 0;
        for (int k = 0; k < 12; ++k) v += std::sin(2.0 * kPi * f[k] * i / rate + ph[k]);
        b[i] = static_cast<float>(amp * v);
    }
    return b;
}

static double power(const Buf &b, uint32_t from, uint32_t to) {
    double s = 0;
    for (uint32_t i = from; i < to; ++i) s += static_cast<double>(b[i]) * b[i];
    return s / (to - from);
}
static double db(double p) { return 10.0 * std::log10(p + 1e-30); }

struct Layout {
    const char *name;
    uint32_t id;
};
static const Layout kLayouts[] = {{"5.1", N60_LAYOUT_5_1}, {"7.1", N60_LAYOUT_7_1}, {"7.1.4", N60_LAYOUT_7_1_4},
                                  {"5.1.4", N60_LAYOUT_5_1_4}, {"9.1.6", N60_LAYOUT_9_1_6}};

static n60_upmix_config makeConfig(uint32_t layoutId, double rate, float strength) {
    n60_layout layout;
    std::memset(&layout, 0, sizeof layout);
    n60_layout_standard(layoutId, &layout);
    n60_upmix_config cfg;
    std::memset(&cfg, 0, sizeof cfg);
    cfg.structSize = sizeof cfg;
    cfg.channelCount = layout.channelCount;
    for (uint32_t c = 0; c < layout.channelCount; ++c) cfg.roles[c] = layout.roles[c];
    cfg.sampleRate = rate;
    cfg.strength = strength;
    cfg.seed = 12345;
    return cfg;
}

static std::vector<Buf> run(const n60_upmix_config &cfg, const Buf &l, const Buf &r, uint32_t block = 0) {
    std::vector<Buf> lanes(cfg.channelCount, Buf(l.size(), 0.0f));
    float *ptrs[N60_LAYOUT_MAX_CHANNELS];
    for (uint32_t c = 0; c < cfg.channelCount; ++c) ptrs[c] = lanes[c].data();
    const int32_t st = n60_upmix_process_offline(&cfg, l.data(), r.data(), static_cast<uint32_t>(l.size()), ptrs, block);
    CHECK(st == N60_UPMIX_OK, "process_offline status");
    return lanes;
}

static int laneOf(const n60_upmix_config &cfg, uint32_t role) {
    for (uint32_t c = 0; c < cfg.channelCount; ++c)
        if (cfg.roles[c] == role) return static_cast<int>(c);
    return -1;
}
static bool leftSide(uint32_t r) { return r == 5 || r == 7 || r == 9 || r == 11 || r == 13 || r == 15; }
static bool rightSide(uint32_t r) { return r == 6 || r == 8 || r == 10 || r == 12 || r == 14 || r == 16; }

static void testAbiAndRates() {
    CHECK(n60_upmix_abi_version() == N60_UPMIX_ABI_VERSION, "abi version");
    const uint32_t frame[] = {1024, 1024, 2048, 2048, 4096, 4096, 8192, 8192};
    for (int i = 0; i < 8; ++i) {
        CHECKF(n60_upmix_frame_length(kRates[i]) == frame[i], "frame length at %.0f", kRates[i]);
        CHECK(n60_upmix_latency_frames(kRates[i]) == frame[i], "latency is one frame");
        const double ms = 1000.0 * n60_upmix_latency_frames(kRates[i]) / kRates[i];
        CHECKF(ms > 20.0 && ms < 24.0, "latency %.2f ms at %.0f", ms, kRates[i]);
    }
    CHECK(n60_upmix_frame_length(1000.0) == 0, "rate too low");
    CHECK(n60_upmix_frame_length(1e6) == 0, "rate too high");
}

static void testBadArguments() {
    Buf l(4096, 0.0f), r(4096, 0.0f);
    float *ptrs[2] = {l.data(), r.data()};
    n60_upmix_config cfg = makeConfig(N60_LAYOUT_5_1, 48000, 0.5f);
    float *lanes[N60_LAYOUT_MAX_CHANNELS];
    std::vector<Buf> store(cfg.channelCount, Buf(4096));
    for (uint32_t c = 0; c < cfg.channelCount; ++c) lanes[c] = store[c].data();
    CHECK(n60_upmix_process_offline(nullptr, l.data(), r.data(), 4096, lanes, 0) != N60_UPMIX_OK, "null config");
    CHECK(n60_upmix_process_offline(&cfg, nullptr, r.data(), 4096, lanes, 0) != N60_UPMIX_OK, "null left");
    CHECK(n60_upmix_process_offline(&cfg, l.data(), r.data(), 4096, lanes, 0) == N60_UPMIX_OK, "good call");
    n60_upmix_config bad = cfg;
    bad.sampleRate = 1000;
    CHECK(n60_upmix_process_offline(&bad, l.data(), r.data(), 4096, lanes, 0) != N60_UPMIX_OK, "bad rate");
    bad = cfg;
    bad.strength = 1.5f;
    CHECK(n60_upmix_process_offline(&bad, l.data(), r.data(), 4096, lanes, 0) != N60_UPMIX_OK, "bad strength");
    bad = cfg;
    bad.roles[1] = bad.roles[0];  // duplicate role, and no front right
    CHECK(n60_upmix_process_offline(&bad, l.data(), r.data(), 4096, lanes, 0) != N60_UPMIX_OK, "duplicate role");
    bad = cfg;
    bad.structSize = 4;
    CHECK(n60_upmix_process_offline(&bad, l.data(), r.data(), 4096, lanes, 0) != N60_UPMIX_OK, "bad struct size");
    (void)ptrs;
}

// Strength 0: the front pair is the input delayed by the latency (to -120 dB), every other lane is silent.
static void testStrengthZeroIsDelayedInput() {
    for (double rate : kRates) {
        const uint32_t n = static_cast<uint32_t>(rate * 1.2);
        const Buf l = multisine(1, rate, n, 0.1), r = multisine(2, rate, n, 0.1);
        const n60_upmix_config cfg = makeConfig(N60_LAYOUT_7_1_4, rate, 0.0f);
        const std::vector<Buf> out = run(cfg, l, r);
        const uint32_t lat = n60_upmix_latency_frames(rate);
        double err = 0, ref = 0;
        for (uint32_t i = lat; i < n; ++i) {
            const double dl = out[laneOf(cfg, N60_ROLE_FRONT_LEFT)][i] - l[i - lat];
            const double dr = out[laneOf(cfg, N60_ROLE_FRONT_RIGHT)][i] - r[i - lat];
            err += dl * dl + dr * dr;
            ref += static_cast<double>(l[i - lat]) * l[i - lat] + static_cast<double>(r[i - lat]) * r[i - lat];
        }
        CHECKF(db(err / ref) < -120.0, "strength 0 error %.1f dB at %.0f", db(err / ref), rate);
        for (uint32_t c = 0; c < cfg.channelCount; ++c) {
            if (cfg.roles[c] == N60_ROLE_FRONT_LEFT || cfg.roles[c] == N60_ROLE_FRONT_RIGHT) continue;
            double peak = 0;
            for (float v : out[c]) peak = std::fmax(peak, std::fabs(v));
            CHECKF(peak == 0.0, "strength 0: lane %u silent (peak %g) at %.0f", c, peak, rate);
        }
    }
}

// The measured delay equals the reported latency.
static void testLatencyMatches() {
    for (double rate : kRates) {
        const uint32_t n = static_cast<uint32_t>(rate * 0.6);
        Buf l(n, 0.0f), r(n, 0.0f);
        const uint32_t at = 3001;
        l[at] = 1.0f;
        const n60_upmix_config cfg = makeConfig(N60_LAYOUT_5_1, rate, 0.0f);
        const std::vector<Buf> out = run(cfg, l, r);
        uint32_t peak = 0;
        const Buf &fl = out[laneOf(cfg, N60_ROLE_FRONT_LEFT)];
        for (uint32_t i = 0; i < n; ++i)
            if (std::fabs(fl[i]) > std::fabs(fl[peak])) peak = i;
        CHECKF(peak == at + n60_upmix_latency_frames(rate), "measured delay %u at %.0f", peak - at, rate);
        CHECKF(std::fabs(fl[peak] - 1.0f) < 1e-4f, "impulse level %g at %.0f", fl[peak], rate);
    }
}

// Mono at 100%: the centre carries the programme; the front pair and every ambient lane are far below it.
static void testMonoGoesToCentre() {
    for (const Layout &lay : kLayouts) {
        for (double rate : kRates) {
            if (lay.id != N60_LAYOUT_7_1_4 && rate != 48000 && rate != 384000) continue;
            const uint32_t n = static_cast<uint32_t>(rate * 3.0);
            const Buf m = multisine(5, rate, n, 0.1);
            const n60_upmix_config cfg = makeConfig(lay.id, rate, 1.0f);
            const std::vector<Buf> out = run(cfg, m, m);
            const uint32_t from = static_cast<uint32_t>(rate * 2.0);
            const double pin = power(m, from, n);
            const double pc = power(out[laneOf(cfg, N60_ROLE_FRONT_CENTER)], from, n);
            const double pl = power(out[laneOf(cfg, N60_ROLE_FRONT_LEFT)], from, n);
            const double pr = power(out[laneOf(cfg, N60_ROLE_FRONT_RIGHT)], from, n);
            CHECKF(db(pc) - db(pl) >= 20.0 && db(pc) - db(pr) >= 20.0, "%s mono: C %.1f dB, L %.1f, R %.1f at %.0f", lay.name,
                   db(pc), db(pl), db(pr), rate);
            CHECKF(std::fabs(db(pc) - db(2.0 * pin)) < 0.5, "%s mono: C power %.2f dB vs input %.2f at %.0f", lay.name,
                   db(pc), db(2.0 * pin), rate);
            for (uint32_t c = 0; c < cfg.channelCount; ++c) {
                const uint32_t role = cfg.roles[c];
                if (role == N60_ROLE_FRONT_LEFT || role == N60_ROLE_FRONT_RIGHT || role == N60_ROLE_FRONT_CENTER) continue;
                CHECKF(db(power(out[c], from, n)) - db(pin) < -40.0, "%s mono: lane %u (role %u) %.1f dB at %.0f", lay.name, c,
                       role, db(power(out[c], from, n)) - db(pin), rate);
            }
        }
    }
}

// Uncorrelated noise: ambience reaches the surrounds and heights at the design level, the centre stays quiet.
static void testAmbienceDesignLevel() {
    const double kA = N60_UPMIX_AMBIENCE_FRACTION;
    for (const Layout &lay : kLayouts) {
        for (double rate : kRates) {
            if (lay.id != N60_LAYOUT_7_1_4 && rate != 48000 && rate != 384000) continue;
            const uint32_t n = static_cast<uint32_t>(rate * 4.0);
            const double sigma = 0.1;
            const Buf l = noise(11, n, sigma), r = noise(12, n, sigma);
            const n60_upmix_config cfg = makeConfig(lay.id, rate, 1.0f);
            const std::vector<Buf> out = run(cfg, l, r);
            const uint32_t from = static_cast<uint32_t>(rate * 2.5);
            uint32_t nl = 0, nr = 0;
            for (uint32_t c = 0; c < cfg.channelCount; ++c) {
                if (leftSide(cfg.roles[c])) ++nl;
                if (rightSide(cfg.roles[c])) ++nr;
            }
            const double band = std::fmin(1.0, N60_UPMIX_MAX_HZ / (rate / 2.0));
            const double pin = sigma * sigma;
            for (uint32_t c = 0; c < cfg.channelCount; ++c) {
                const uint32_t role = cfg.roles[c];
                if (!leftSide(role) && !rightSide(role)) continue;
                const double expect = pin * band * kA / (leftSide(role) ? nl : nr);
                const double got = power(out[c], from, n);
                CHECKF(std::fabs(db(got) - db(expect)) < 1.0, "%s noise: lane %u (role %u) %.2f dB vs design %.2f at %.0f", lay.name,
                       c, role, db(got), db(expect), rate);
            }
            const double pc = power(out[laneOf(cfg, N60_ROLE_FRONT_CENTER)], from, n);
            CHECKF(db(pc) - db(pin) < -20.0, "%s noise: C %.1f dB below input at %.0f", lay.name, db(pc) - db(pin), rate);
            CHECK(power(out[laneOf(cfg, N60_ROLE_LFE)], 0, n) == 0.0, "LFE silent");
        }
    }
}

// A hard-left tone stays in the left speaker.
static void testHardLeftStaysLeft() {
    for (double rate : kRates) {
        const uint32_t n = static_cast<uint32_t>(rate * 3.0);
        Buf l(n), r(n, 0.0f);
        for (uint32_t i = 0; i < n; ++i) l[i] = static_cast<float>(0.2 * std::sin(2.0 * kPi * 1000.0 * i / rate));
        const n60_upmix_config cfg = makeConfig(N60_LAYOUT_7_1_4, rate, 1.0f);
        const std::vector<Buf> out = run(cfg, l, r);
        const uint32_t from = static_cast<uint32_t>(rate * 2.0);
        const double pl = power(out[laneOf(cfg, N60_ROLE_FRONT_LEFT)], from, n);
        for (uint32_t c = 0; c < cfg.channelCount; ++c) {
            if (cfg.roles[c] == N60_ROLE_FRONT_LEFT) continue;
            CHECKF(db(power(out[c], from, n)) - db(pl) < -40.0, "hard left: lane %u (role %u) %.1f dB at %.0f", c, cfg.roles[c],
                   db(power(out[c], from, n)) - db(pl), rate);
        }
        CHECKF(std::fabs(db(pl) - db(power(l, from, n))) < 0.5, "hard left: L level at %.0f", rate);
    }
}

// Total output power equals input power at 0, 50 and 100 %, for a mono and for an uncorrelated programme.
static void testPowerPreserved() {
    const float strengths[] = {0.0f, 0.5f, 1.0f};
    for (double rate : kRates) {
        for (int kind = 0; kind < 2; ++kind) {
            const uint32_t n = static_cast<uint32_t>(rate * 4.0);
            const Buf l = kind == 0 ? multisine(7, rate, n, 0.1) : noise(21, n, 0.1);
            const Buf r = kind == 0 ? l : noise(22, n, 0.1);
            const uint32_t from = static_cast<uint32_t>(rate * 2.5);
            for (float s : strengths) {
                const n60_upmix_config cfg = makeConfig(N60_LAYOUT_7_1_4, rate, s);
                const std::vector<Buf> out = run(cfg, l, r);
                double pout = 0;
                for (uint32_t c = 0; c < cfg.channelCount; ++c) pout += power(out[c], from, n);
                const double pin = power(l, from - 0, n) + power(r, from, n);
                CHECKF(std::fabs(db(pout) - db(pin)) < 0.5, "power %s s=%.1f: %.2f dB vs %.2f at %.0f", kind ? "noise" : "mono",
                       s, db(pout), db(pin), rate);
            }
        }
    }
}

// The centre share grows with strength.
static void testStrengthIsMonotonic() {
    const double rate = 48000;
    const uint32_t n = static_cast<uint32_t>(rate * 3.0);
    const Buf m = multisine(5, rate, n, 0.1);
    double last = -1;
    for (float s : {0.0f, 0.25f, 0.5f, 0.75f, 1.0f}) {
        const n60_upmix_config cfg = makeConfig(N60_LAYOUT_5_1, rate, s);
        const std::vector<Buf> out = run(cfg, m, m);
        const double pc = power(out[laneOf(cfg, N60_ROLE_FRONT_CENTER)], static_cast<uint32_t>(rate * 2.0), n);
        CHECKF(pc > last, "centre power rises with strength (s=%.2f)", s);
        last = pc;
    }
}

// Non-finite input is sanitised; two runs are bit-identical; the block size does not change the result.
static void testRobustAndDeterministic() {
    for (double rate : kRates) {
        const uint32_t n = static_cast<uint32_t>(rate * 0.8);
        Buf l = noise(31, n, 0.1), r = noise(32, n, 0.1);
        l[1000] = NAN;
        r[2000] = INFINITY;
        l[3000] = -INFINITY;
        r[4000] = 3e30f;
        const n60_upmix_config cfg = makeConfig(N60_LAYOUT_7_1_4, rate, 0.8f);
        const std::vector<Buf> a = run(cfg, l, r), b = run(cfg, l, r);
        bool finite = true, same = true;
        for (uint32_t c = 0; c < cfg.channelCount; ++c) {
            for (float v : a[c]) finite = finite && std::isfinite(v);
            same = same && std::memcmp(a[c].data(), b[c].data(), n * sizeof(float)) == 0;
        }
        CHECKF(finite, "non-finite input sanitised at %.0f", rate);
        CHECKF(same, "two runs bit-identical at %.0f", rate);
        for (uint32_t block : {1u, 7u, 256u, 1000u, 4096u}) {
            const std::vector<Buf> c2 = run(cfg, l, r, block);
            bool eq = true;
            for (uint32_t c = 0; c < cfg.channelCount; ++c) eq = eq && std::memcmp(a[c].data(), c2[c].data(), n * sizeof(float)) == 0;
            CHECKF(eq, "block size %u gives the same output at %.0f", block, rate);
        }
        // A different seed changes the decorrelated lanes.
        n60_upmix_config other = cfg;
        other.seed = 999;
        const std::vector<Buf> d = run(other, l, r);
        const int sl = laneOf(cfg, N60_ROLE_SIDE_LEFT);
        CHECK(std::memcmp(a[sl].data(), d[sl].data(), n * sizeof(float)) != 0, "seed changes the decorrelators");
    }
}

// Speakers of one side carry decorrelated copies: no two ambient lanes are alike.
static void testDecorrelation() {
    const double rate = 48000;
    const uint32_t n = static_cast<uint32_t>(rate * 4.0);
    const Buf l = noise(41, n, 0.1), r = noise(42, n, 0.1);
    const n60_upmix_config cfg = makeConfig(N60_LAYOUT_7_1_4, rate, 1.0f);
    const std::vector<Buf> out = run(cfg, l, r);
    std::vector<uint32_t> amb;
    for (uint32_t c = 0; c < cfg.channelCount; ++c)
        if (leftSide(cfg.roles[c]) || rightSide(cfg.roles[c])) amb.push_back(c);
    const uint32_t from = static_cast<uint32_t>(rate * 2.5);
    for (size_t i = 0; i < amb.size(); ++i)
        for (size_t j = i + 1; j < amb.size(); ++j) {
            double xy = 0, xx = 0, yy = 0;
            for (uint32_t k = from; k < n; ++k) {
                const double x = out[amb[i]][k], y = out[amb[j]][k];
                xy += x * y;
                xx += x * x;
                yy += y * y;
            }
            const double rho = xy / std::sqrt(xx * yy + 1e-30);
            CHECKF(std::fabs(rho) < 0.5, "ambient lanes %u and %u correlation %.2f", amb[i], amb[j], rho);
        }
}

// ---- E14 S1b: correlation mask and level-only panning ----

// A tone of amplitude `amp` at `freq`, phase offset `phase` radians.
static Buf tone(double rate, uint32_t n, double amp, double freq, double phase) {
    Buf b(n);
    for (uint32_t i = 0; i < n; ++i) b[i] = static_cast<float>(amp * std::sin(2.0 * kPi * freq * i / rate + phase));
    return b;
}

// Pairwise constant-power target over L, C, R at strength 1 for pan angle theta (radians, 0 = left, pi/2 = right).
static void pairwiseTarget(double theta, double g[3]) {
    const double q = kPi / 4.0;
    if (theta < q) {
        const double a = theta / q * (kPi / 2.0);
        g[0] = std::cos(a); g[1] = std::sin(a); g[2] = 0.0;
    } else {
        const double a = (theta - q) / q * (kPi / 2.0);
        g[0] = 0.0; g[1] = std::cos(a); g[2] = std::sin(a);
    }
}

// A tone amplitude-panned at 0..90 degrees lands on L, C, R at the pairwise constant-power target (100 %).
static void testPannedToneLandsOnTarget() {
    for (double rate : kRates) {
        const uint32_t n = static_cast<uint32_t>(rate * 1.5), from = static_cast<uint32_t>(rate * 1.0);
        for (int deg = 0; deg <= 90; deg += 15) {
            const double th = deg * kPi / 180.0;
            const Buf l = tone(rate, n, 0.2 * std::cos(th), 1000.0, 0.0), r = tone(rate, n, 0.2 * std::sin(th), 1000.0, 0.0);
            const n60_upmix_config cfg = makeConfig(N60_LAYOUT_5_1, rate, 1.0f);
            const std::vector<Buf> out = run(cfg, l, r);
            const double pin = power(l, from, n) + power(r, from, n);
            double g[3];
            pairwiseTarget(th, g);
            const uint32_t roles[3] = {N60_ROLE_FRONT_LEFT, N60_ROLE_FRONT_CENTER, N60_ROLE_FRONT_RIGHT};
            for (int j = 0; j < 3; ++j) {
                const double got = power(out[laneOf(cfg, roles[j])], from, n);
                if (g[j] * g[j] > 1e-3)
                    CHECKF(std::fabs(db(got) - db(g[j] * g[j] * pin)) < 0.5, "pan %d deg: lane %d %.2f dB vs target %.2f at %.0f",
                           deg, j, db(got), db(g[j] * g[j] * pin), rate);
                else
                    CHECKF(db(got) - db(pin) < -40.0, "pan %d deg: lane %d %.1f dB re input at %.0f", deg, j, db(got) - db(pin),
                           rate);
            }
            for (uint32_t c = 0; c < cfg.channelCount; ++c)
                if (leftSide(cfg.roles[c]) || rightSide(cfg.roles[c]))
                    CHECKF(db(power(out[c], from, n)) - db(pin) < -40.0, "pan %d deg: ambient lane %u at %.0f", deg, c, rate);
            if (deg == 30 && (rate == 48000 || rate == 384000)) {
                for (uint32_t block : {1u, 7u, 256u, 4096u}) {
                    const std::vector<Buf> b = run(cfg, l, r, block);
                    bool eq = true;
                    for (uint32_t c = 0; c < cfg.channelCount; ++c)
                        eq = eq && std::memcmp(out[c].data(), b[c].data(), n * sizeof(float)) == 0;
                    CHECKF(eq, "panned tone: block %u bit-identical at %.0f", block, rate);
                }
            }
        }
    }
}

// The pan index reads level only: a 30 degree level pan gives the same L:C:R with 0 and 20 degrees inter-channel phase.
static void testPanIgnoresPhase() {
    for (double rate : kRates) {
        const uint32_t n = static_cast<uint32_t>(rate * 1.5), from = static_cast<uint32_t>(rate * 1.0);
        const double th = 30.0 * kPi / 180.0;
        double lc[2] = {0, 0};
        for (int k = 0; k < 2; ++k) {
            const double phase = k == 0 ? 0.0 : -20.0 * kPi / 180.0;
            const Buf l = tone(rate, n, 0.2 * std::cos(th), 1000.0, 0.0), r = tone(rate, n, 0.2 * std::sin(th), 1000.0, phase);
            const n60_upmix_config cfg = makeConfig(N60_LAYOUT_5_1, rate, 1.0f);
            const std::vector<Buf> out = run(cfg, l, r);
            const double pl = power(out[laneOf(cfg, N60_ROLE_FRONT_LEFT)], from, n);
            const double pc = power(out[laneOf(cfg, N60_ROLE_FRONT_CENTER)], from, n);
            const double pr = power(out[laneOf(cfg, N60_ROLE_FRONT_RIGHT)], from, n);
            lc[k] = db(pc) - db(pl);
            CHECKF(db(pr) - db(pl + pc) < -40.0, "30 deg pan, phase %d: R %.1f dB re L+C at %.0f", k * 20, db(pr) - db(pl + pc),
                   rate);
        }
        CHECKF(std::fabs(lc[0] - lc[1]) < 0.5, "30 deg pan: C/L %.2f dB at 0 deg phase vs %.2f at 20 deg at %.0f", lc[0], lc[1],
               rate);
    }
}

// Anti-phase programme (L = -R) is never centred: C silent, surrounds at the ambience design level.
static void testAntiPhaseIsAmbience() {
    const double kA = N60_UPMIX_AMBIENCE_FRACTION;
    for (const Layout &lay : kLayouts) {
        for (double rate : kRates) {
            if (lay.id != N60_LAYOUT_7_1_4 && rate != 48000 && rate != 384000) continue;
            const uint32_t n = static_cast<uint32_t>(rate * 4.0), from = static_cast<uint32_t>(rate * 2.5);
            const double sigma = 0.1;
            const Buf l = noise(51, n, sigma);
            Buf r(n);
            for (uint32_t i = 0; i < n; ++i) r[i] = -l[i];
            const n60_upmix_config cfg = makeConfig(lay.id, rate, 1.0f);
            const std::vector<Buf> out = run(cfg, l, r);
            const double pin = sigma * sigma;
            const double pc = power(out[laneOf(cfg, N60_ROLE_FRONT_CENTER)], from, n);
            CHECKF(db(pc) - db(2.0 * pin) < -40.0, "%s anti-phase: C %.1f dB re input at %.0f", lay.name, db(pc) - db(2.0 * pin),
                   rate);
            uint32_t nl = 0, nr = 0;
            for (uint32_t c = 0; c < cfg.channelCount; ++c) {
                if (leftSide(cfg.roles[c])) ++nl;
                if (rightSide(cfg.roles[c])) ++nr;
            }
            const double band = std::fmin(1.0, N60_UPMIX_MAX_HZ / (rate / 2.0));
            for (uint32_t c = 0; c < cfg.channelCount; ++c) {
                const uint32_t role = cfg.roles[c];
                if (!leftSide(role) && !rightSide(role)) continue;
                const double expect = pin * band * kA / (leftSide(role) ? nl : nr);
                const double got = power(out[c], from, n);
                CHECKF(std::fabs(db(got) - db(expect)) < 1.0, "%s anti-phase: lane %u (role %u) %.2f dB vs design %.2f at %.0f",
                       lay.name, c, role, db(got), db(expect), rate);
            }
        }
    }
}

// An equal-level tone with R a quarter period late (correlation near 0) is not centred.
static void testQuarterPeriodShiftNotCentred() {
    for (double rate : kRates) {
        const uint32_t n = static_cast<uint32_t>(rate * 1.5), from = static_cast<uint32_t>(rate * 1.0);
        const Buf l = tone(rate, n, 0.2, 1000.0, 0.0), r = tone(rate, n, 0.2, 1000.0, -kPi / 2.0);
        const n60_upmix_config cfg = makeConfig(N60_LAYOUT_5_1, rate, 1.0f);
        const std::vector<Buf> out = run(cfg, l, r);
        const double pin = power(l, from, n) + power(r, from, n);
        const double pc = power(out[laneOf(cfg, N60_ROLE_FRONT_CENTER)], from, n);
        CHECKF(db(pc) - db(pin) < -20.0, "quarter-period shift: C %.1f dB re input at %.0f", db(pc) - db(pin), rate);
    }
}

// Left-only noise (R silent) stays on L at every strength.
static void testLeftOnlyNoiseStaysLeft() {
    for (double rate : kRates) {
        const uint32_t n = static_cast<uint32_t>(rate * 1.5), from = static_cast<uint32_t>(rate * 1.0);
        const Buf l = noise(61, n, 0.1), r(n, 0.0f);
        for (float st : {0.0f, 0.25f, 0.5f, 0.75f, 1.0f}) {
            const n60_upmix_config cfg = makeConfig(N60_LAYOUT_7_1_4, rate, st);
            const std::vector<Buf> out = run(cfg, l, r);
            const double pl = power(out[laneOf(cfg, N60_ROLE_FRONT_LEFT)], from, n);
            CHECKF(std::fabs(db(pl) - db(power(l, from, n))) < 0.5, "left-only s=%.2f: L level at %.0f", st, rate);
            for (uint32_t c = 0; c < cfg.channelCount; ++c) {
                if (cfg.roles[c] == N60_ROLE_FRONT_LEFT) continue;
                CHECKF(db(power(out[c], from, n)) - db(pl) < -40.0, "left-only s=%.2f: lane %u (role %u) %.1f dB at %.0f", st, c,
                       cfg.roles[c], db(power(out[c], from, n)) - db(pl), rate);
            }
        }
    }
}

// Noise low-passed by four one-pole sections at 6 kHz: inside the band the engine steers (to 20 kHz) at every rate.
static Buf bandNoise(uint32_t seed, double rate, uint32_t n, double rms) {
    Buf x = noise(seed, n, 1.0);
    const double a = 1.0 - std::exp(-2.0 * kPi * 6000.0 / rate);
    double z[4] = {};
    for (uint32_t i = 0; i < n; ++i) {
        double v = x[i];
        for (double &s : z) v = s += a * (v - s);
        x[i] = static_cast<float>(v);
    }
    const double p = power(x, 0, n);
    for (float &v : x) v = static_cast<float>(v * rms / std::sqrt(p + 1e-30));
    return x;
}

// E14 S2 (G6): the one-sided rule is a taper, not a switch. Left noise with independent right noise swept from -50 to -70 dB:
// above -55 dB the pair is uncorrelated (ambience to the surrounds), below -65 dB it is one-sided (all primary, nothing in the
// surrounds), and in between the surround power falls steadily. A switch would drop the whole ambience share in one 2.5 dB
// step; the taper (ambience amplitude linear in dB over the 10 dB band) moves at most about 0.44 of it per step.
static void testOneSidedTaper() {
    for (double rate : kRates) {
        const uint32_t n = static_cast<uint32_t>(rate * 1.5), from = static_cast<uint32_t>(rate * 1.0);
        const Buf l = bandNoise(71, rate, n, 0.1);
        const Buf r0 = bandNoise(72, rate, n, 0.1);
        const double pl = power(l, from, n);
        double sur[9];
        for (int k = 0; k <= 8; ++k) {
            const double rel = -50.0 - 2.5 * k;
            const float g = static_cast<float>(std::pow(10.0, rel / 20.0));
            Buf r(n);
            for (uint32_t i = 0; i < n; ++i) r[i] = g * r0[i];
            const n60_upmix_config cfg = makeConfig(N60_LAYOUT_5_1, rate, 1.0f);
            const std::vector<Buf> out = run(cfg, l, r);
            sur[k] = (power(out[laneOf(cfg, N60_ROLE_SIDE_LEFT)], from, n) + power(out[laneOf(cfg, N60_ROLE_SIDE_RIGHT)], from, n)) / pl;
            if (k > 0) {
                CHECKF(sur[k] <= sur[k - 1] * 1.05 + 1e-9, "taper at %.0f: surrounds rise from %.3f to %.3f at %.1f dB", rate,
                       sur[k - 1], sur[k], rel);
                CHECKF(sur[k - 1] - sur[k] < 0.6 * sur[0], "taper at %.0f: a step of %.3f of %.3f at %.1f dB", rate,
                       sur[k - 1] - sur[k], sur[0], rel);
            }
        }
        CHECKF(db(sur[0]) > -4.0, "taper at %.0f: uncorrelated at -50 dB goes to the surrounds (%.1f dB)", rate, db(sur[0]));
        CHECKF(sur[4] < 0.7 * sur[0] && sur[4] > 0.05 * sur[0], "taper at %.0f: -60 dB is part way (%.3f of %.3f)", rate, sur[4],
               sur[0]);
        CHECKF(db(sur[8]) < -30.0, "taper at %.0f: one-sided at -70 dB stays on the front (%.1f dB)", rate, db(sur[8]));
    }
}

// E14 S2 (G6): power is preserved for a partially correlated pair (r about 0.7, inside the mask's 0.5..0.9 transition).
static void testPartiallyCorrelatedPower() {
    for (double rate : kRates) {
        const uint32_t n = static_cast<uint32_t>(rate * 3.0), from = static_cast<uint32_t>(rate * 2.0);
        const Buf c = noise(81, n, 0.1), a = noise(82, n, 0.065), b = noise(83, n, 0.065);
        Buf l(n), r(n);
        for (uint32_t i = 0; i < n; ++i) {
            l[i] = c[i] + a[i];
            r[i] = c[i] + b[i];
        }
        const double pin = power(l, from, n) + power(r, from, n);
        for (float s : {0.0f, 0.5f, 1.0f}) {
            const n60_upmix_config cfg = makeConfig(N60_LAYOUT_7_1_4, rate, s);
            const std::vector<Buf> out = run(cfg, l, r);
            double pout = 0.0;
            for (uint32_t k = 0; k < cfg.channelCount; ++k) pout += power(out[k], from, n);
            CHECKF(std::fabs(db(pout) - db(pin)) < 0.5, "partial correlation s=%.1f at %.0f: %.2f dB vs %.2f", s, rate, db(pout),
                   db(pin));
        }
    }
}

int main() {
    testOneSidedTaper();
    testPartiallyCorrelatedPower();
    testAbiAndRates();
    testBadArguments();
    testStrengthZeroIsDelayedInput();
    testLatencyMatches();
    testMonoGoesToCentre();
    testAmbienceDesignLevel();
    testHardLeftStaysLeft();
    testPowerPreserved();
    testStrengthIsMonotonic();
    testRobustAndDeterministic();
    testDecorrelation();
    testPannedToneLandsOnTarget();
    testPanIgnoresPhase();
    testAntiPhaseIsAmbience();
    testQuarterPeriodShiftNotCentred();
    testLeftOnlyNoiseStaysLeft();
    if (failures == 0) std::printf("n60core_upmix: all checks passed\n");
    return failures == 0 ? 0 : 1;
}
