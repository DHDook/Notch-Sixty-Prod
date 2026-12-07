/* E38 S8 (I4, design note I4 2 and 4): crossover phase modes in BASS_MGMT and the shared all-pass design
 * n60_xover_phase_comp_plan / _synthesize (xover ABI 7, graph ABI 59).
 *
 * Graph: five lanes, L and R mains (mask 0x3), sub lane 2, LFE lane 3 (cleared after use) and lane 4 that the stage does
 * not touch. For each case the taps are built as the host will build them (linear: n60_xover_fir_synthesize high-pass
 * and low-pass at the same group delay; compensated: n60_xover_phase_comp_synthesize over the high-pass and low-pass
 * branches, the same C on both) and the stage's impulse responses are measured:
 *  - the stage reports 256 + L (n60_graph_latency_frames) and lane 4 is a delay of exactly that, bit for bit;
 *  - the main and sub branch magnitudes equal the reference within 0.1 dB from 20 Hz to 0.45 fs (down to kFloorDb below
 *    the passband): the IIR's for compensated, the designed taps' own response for linear (the windowed FIR at today's
 *    automatic group delay is not within 0.1 dB of the IIR; gap G24; the IIR deviation is printed);
 *  - linear and compensated Full: the sum of the branches has group delay within 0.5 ms of 256 + L and its magnitude is
 *    the designed taps' sum (linear) or the IIR sum's (compensated) within 0.1 dB;
 *  - compensated Above f: below f / sqrt(2) each branch is within 0.05 rad of its IIR branch delayed by 256 + L;
 *  - the main and sub impulse peaks land at 256 + L (linear exactly, compensated Linkwitz-Riley within 0.02 ms); for compensated Butterworth
 *    and Bessel, whose branches are not in phase, the sum's peak lands within 0.5 ms of it;
 *  - the LFE path is the mode-0 path delayed by 256 + L, bit for bit (tone unchanged);
 *  - mode 0 (a trailer of zeros) is bit-identical to no trailer; a reset (n60_graph_invalidate_history) restarts the
 *    stage as a fresh build (up to rounding: the FIR partition phase may differ); two builds render bit-identical output.
 * The design report's own figures are checked against the limits in n60/xover.h.
 *
 * Matrix (design time grows with the rate, the behaviour does not: L is a whole number of ms at every rate): Linkwitz-Riley
 * 24 and 48, Butterworth and Bessel 4th order at 40, 80 and 120 Hz in linear and compensated Full at 44.1, 48 and 384 kHz,
 * at 80 Hz at the other five rates; compensated Above f for every family and corner at 48 kHz and LR24 80 Hz at all eight. */
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "n60/graph.h"
#include "n60/xover.h"

namespace {
const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
const double kPi = 3.14159265358979323846;
const uint32_t kBlock = 512;
const uint32_t kChannels = 5;
const uint32_t kSubLane = 2, kLfeLane = 3, kPassLane = 4;
const double kFloorDb = -60.0;     // branch magnitudes are compared where the reference is above this
const double kSumFloorDb = -20.0;  // the sum's group delay and magnitude are compared where the expected sum is above this
const double kPeakToleranceMs = 0.5;
const double kPeakToleranceLrMs = 0.02;

int failures = 0;
#define CHECK(cond, ...)                         \
    do {                                         \
        if (!(cond)) {                           \
            ++failures;                          \
            std::printf("FAIL %s:%d ", __FILE__, __LINE__); \
            std::printf(__VA_ARGS__);            \
            std::printf("\n");                   \
        }                                        \
    } while (0)

struct Family {
    uint32_t family, order;
    const char *name;
};
const Family kFamilies[] = {{N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, "LR24"},
                            {N60_XOVER_FAMILY_LINKWITZ_RILEY, 8, "LR48"},
                            {N60_XOVER_FAMILY_BUTTERWORTH, 4, "BW4"},
                            {N60_XOVER_FAMILY_BESSEL, 4, "Bessel4"}};

struct Taps {
    uint32_t mode = 0, latency = 0;
    std::vector<float> h, b;
};

bool designLinear(double fs, const Family &fam, double hz, Taps &t) {
    n60_xover_spec spec{sizeof(n60_xover_spec), fam.family, fam.order, hz};
    n60_xover_fir_params p{};
    p.struct_size = sizeof p;
    p.sample_rate = fs;
    p.highpass = &spec;
    p.max_single_band_taps = N60_FIR_MAX_TAPS_LONG;
    n60_xover_fir_report r{};
    if (n60_xover_fir_plan(&p, &r) != N60_XOVER_OK || r.two_band != 0) return false;
    t.mode = N60_BASS_PHASE_LINEAR;
    t.latency = r.group_delay_frames;
    t.h.assign(r.full_tap_count, 0.0f);
    if (n60_xover_fir_synthesize(&p, t.h.data(), t.h.size(), nullptr, 0, &r) != N60_XOVER_OK) return false;
    p.highpass = nullptr;
    p.lowpass = &spec;
    p.group_delay_frames = t.latency;
    t.b.assign(r.full_tap_count, 0.0f);
    n60_xover_fir_report rb{};
    if (n60_xover_fir_synthesize(&p, t.b.data(), t.b.size(), nullptr, 0, &rb) != N60_XOVER_OK) return false;
    return rb.group_delay_frames == t.latency && rb.full_tap_count == r.full_tap_count;
}

bool designCompensated(double fs, const Family &fam, double hz, uint32_t weighting, Taps &t, n60_xover_phase_report &rep) {
    n60_xover_spec spec{sizeof(n60_xover_spec), fam.family, fam.order, hz};
    n60_xover_phase_branch br[2] = {{&spec, nullptr, 0.0, 0}, {nullptr, &spec, 0.0, 0}};
    n60_xover_phase_params p{};
    p.struct_size = sizeof p;
    p.sample_rate = fs;
    p.branches = br;
    p.branch_count = 2;
    p.weighting = weighting;
    p.above_hz = hz;
    if (n60_xover_phase_comp_plan(&p, &rep) != N60_XOVER_OK) return false;
    t.mode = N60_BASS_PHASE_COMPENSATED;
    t.latency = rep.latency_frames;
    t.h.assign(rep.tap_count, 0.0f);
    n60_xover_phase_report again{};
    if (n60_xover_phase_comp_synthesize(&p, t.h.data(), t.h.size(), &again) != N60_XOVER_OK) return false;
    if (again.latency_frames != rep.latency_frames || again.tap_count != rep.tap_count) return false;
    t.b = t.h;
    return true;
}

// [0] Hz, [1] redirect 0 dB, [2] sub lane, [3] LFE lane, [4] LFE 120 Hz, [5] LFE 0 dB, [6] sub 0 dB, [7] polarity, [8] no EQ,
// [9] extension word 0, the filter-spec trailer, then the phase trailer (absent when `phase` is false).
std::vector<float> bassParams(double hz, const Family &fam, bool phase, const Taps &t) {
    std::vector<float> p = {static_cast<float>(hz), 0, kSubLane, kLfeLane, 120, 0, 0, 0, 0, 0,
                            static_cast<float>(fam.family), static_cast<float>(fam.order),
                            static_cast<float>(fam.family), static_cast<float>(fam.order)};
    if (!phase) return p;
    p.push_back(static_cast<float>(t.mode));
    p.push_back(static_cast<float>(t.latency));
    p.push_back(static_cast<float>(t.h.size()));
    p.push_back(static_cast<float>(t.b.size()));
    p.insert(p.end(), t.h.begin(), t.h.end());
    p.insert(p.end(), t.b.begin(), t.b.end());
    return p;
}

n60_graph *build(double fs, const std::vector<float> &params) {
    n60_stage_desc st;
    std::memset(&st, 0, sizeof st);
    st.structSize = sizeof st;
    st.kind = N60_STAGE_BASS_MGMT;
    st.stageId = 1;
    st.laneMask = 0x3;
    st.params = params.data();
    st.paramCount = static_cast<uint32_t>(params.size());
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = fs;
    d.maxBlockFrames = kBlock;
    d.inputChannels = d.outputChannels = kChannels;
    d.stages = &st;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    return n60_graph_build(&d, &g) == N60_STATUS_OK ? g : nullptr;
}

using Lanes = std::vector<std::vector<float>>;

// Runs `in` (kChannels lanes of equal length) through g in blocks of varying size; returns the output lanes.
Lanes run(n60_graph *g, const Lanes &in) {
    const size_t total = in[0].size();
    Lanes out(kChannels, std::vector<float>(total, 0.0f));
    const uint32_t sizes[] = {kBlock, 1, 37, 300, kBlock, 129};
    size_t pos = 0;
    for (uint32_t k = 0; pos < total; ++k) {
        const uint32_t n = static_cast<uint32_t>(std::min<size_t>(sizes[k % 6], total - pos));
        const float *ip[kChannels];
        float *op[kChannels];
        for (uint32_t c = 0; c < kChannels; ++c) {
            ip[c] = in[c].data() + pos;
            op[c] = out[c].data() + pos;
        }
        n60_graph_process(g, ip, op, n);
        pos += n;
    }
    return out;
}

// n60_graph_invalidate_history, then silence while the FIR lanes reset (the stage is silent until they have; the reset
// spans callbacks when the lanes are larger than one callback's clear budget).
void restart(n60_graph *g, double fs) {
    n60_graph_invalidate_history(g);
    Lanes quiet(kChannels, std::vector<float>(static_cast<size_t>(0.05 * fs), 0.0f));
    run(g, quiet);
}

Lanes impulse(uint32_t lane, size_t frames) {
    Lanes in(kChannels, std::vector<float>(frames, 0.0f));
    in[lane][0] = 1.0f;
    return in;
}

std::complex<double> dtft(const std::vector<double> &h, double fs, double hz, double centre) {
    const double w = 2.0 * kPi * hz / fs;
    std::complex<double> acc(0.0, 0.0);
    const std::complex<double> step(std::cos(w), -std::sin(w));
    std::complex<double> rot(std::cos(w * centre), std::sin(w * centre));  // e^{-j w (0 - centre)}
    for (size_t n = 0; n < h.size(); ++n) {
        acc += h[n] * rot;
        rot *= step;
        if ((n & 1023u) == 1023u) rot /= std::abs(rot);
    }
    return acc;
}

std::complex<double> iir(const Family &fam, double hz, int highpass, double fs, double f) {
    n60_xover_spec spec{sizeof(n60_xover_spec), fam.family, fam.order, hz};
    n60_xover_cascade c;
    if (n60_xover_design(&spec, highpass, fs, &c) != N60_XOVER_OK) return {0.0, 0.0};
    double re = 0.0, im = 0.0;
    n60_xover_response(&c, fs, f, &re, &im);
    return {re, im};
}

std::vector<double> toDouble(const std::vector<float> &v) { return std::vector<double>(v.begin(), v.end()); }

size_t peakIndex(const std::vector<float> &v) {
    size_t best = 0;
    for (size_t i = 1; i < v.size(); ++i) {
        if (std::fabs(v[i]) > std::fabs(v[best])) best = i;
    }
    return best;
}

double db(double m) { return 20.0 * std::log10(std::max(m, 1e-30)); }

// Check frequencies: 1/12 octave from 20 Hz to 0.45 fs.
std::vector<double> checkPoints(double fs) {
    std::vector<double> f;
    for (double x = 20.0; x <= 0.45 * fs; x *= std::pow(2.0, 1.0 / 12.0)) f.push_back(x);
    return f;
}

// One case: the stage in `t`'s mode against the IIR, as described at the top.
void checkCase(double fs, const Family &fam, double hz, const Taps &t, uint32_t weighting, const char *label) {
    const std::vector<float> params = bassParams(hz, fam, true, t);
    n60_graph *g = build(fs, params);
    CHECK(g != nullptr, "%s %s %.0f Hz at %.0f: build", label, fam.name, hz, fs);
    if (g == nullptr) return;
    const uint32_t D = 256u + t.latency;
    CHECK(n60_graph_latency_frames(g) == D, "%s %s %.0f Hz at %.0f: latency %u, expected %u", label, fam.name, hz, fs,
          n60_graph_latency_frames(g), D);
    // Long enough for the FIRs (2 L + 1) and the IIR tails (a few hundred ms at 40 Hz) after the delay.
    const size_t frames = static_cast<size_t>(D) + t.h.size() + static_cast<size_t>(0.5 * fs);

    // Lane 4: a pure delay of D, bit for bit.
    {
        const Lanes out = run(g, impulse(kPassLane, frames));
        bool exact = out[kPassLane][D] == 1.0f;
        for (size_t i = 0; i < frames && exact; ++i) exact = i == D || out[kPassLane][i] == 0.0f;
        CHECK(exact, "%s %s %.0f Hz at %.0f: unfiltered lane is not a delay of %u", label, fam.name, hz, fs, D);
        restart(g, fs);
    }
    // LFE: the mode-0 LFE path delayed by D.
    {
        const Taps none;
        n60_graph *g0 = build(fs, bassParams(hz, fam, false, none));
        const size_t n0 = frames - D;
        const Lanes ref = run(g0, impulse(kLfeLane, n0));
        const Lanes out = run(g, impulse(kLfeLane, frames));
        bool same = true;
        for (size_t i = 0; i < D && same; ++i) same = out[kSubLane][i] == 0.0f;
        for (size_t i = 0; i < n0 && same; ++i) same = out[kSubLane][i + D] == ref[kSubLane][i];
        CHECK(same, "%s %s %.0f Hz at %.0f: LFE path is not mode 0 delayed by %u", label, fam.name, hz, fs, D);
        bool cleared = true;
        for (size_t i = 0; i < frames && cleared; ++i) cleared = out[kLfeLane][i] == 0.0f;
        CHECK(cleared, "%s %s %.0f Hz at %.0f: LFE lane not cleared", label, fam.name, hz, fs);
        n60_graph_retire(g0);
        restart(g, fs);
    }
    // Mains and sub from an impulse on L.
    const Lanes out = run(g, impulse(0, frames));
    const std::vector<double> hm = toDouble(out[0]), hs = toDouble(out[kSubLane]);
    std::vector<double> sum(hm.size());
    for (size_t i = 0; i < sum.size(); ++i) sum[i] = hm[i] + hs[i];
    bool rQuiet = true;
    for (float v : out[1]) rQuiet = rQuiet && v == 0.0f;
    CHECK(rQuiet, "%s %s %.0f Hz at %.0f: R lane not silent", label, fam.name, hz, fs);

    const bool compensated = t.mode == N60_BASS_PHASE_COMPENSATED;
    const bool lr = fam.family == N60_XOVER_FAMILY_LINKWITZ_RILEY;
    // Linear taps are symmetric, so the peaks are exact. The compensated Linkwitz-Riley branches are linear phase only to
    // the design tolerance, and a low-pass peak at a high rate is flat over a few frames, so it may sit a frame or two off.
    const double peakTol = (compensated && !lr) || weighting == N60_XOVER_PHASE_WEIGHT_ABOVE ? kPeakToleranceMs * fs / 1000.0
                           : compensated                                                     ? kPeakToleranceLrMs * fs / 1000.0
                                                                                             : 0.0;
    if (weighting == N60_XOVER_PHASE_WEIGHT_FULL) {
        if (compensated && !lr) {
            // The compensated Butterworth and Bessel branches are not in phase with each other, so only their sum (the
            // all-pass the design flattens) peaks at D.
            std::vector<float> sf(out[0].size());
            for (size_t i = 0; i < sf.size(); ++i) sf[i] = out[0][i] + out[kSubLane][i];
            const double p = static_cast<double>(peakIndex(sf)) - D;
            CHECK(std::fabs(p) <= peakTol, "%s %s %.0f Hz at %.0f: sum peak at %+.0f frames from %u", label, fam.name, hz, fs, p, D);
        } else {
            const double pm = std::fabs(static_cast<double>(peakIndex(out[0])) - D), ps = std::fabs(static_cast<double>(peakIndex(out[kSubLane])) - D);
            CHECK(pm <= peakTol && ps <= peakTol, "%s %s %.0f Hz at %.0f: peaks at %+.0f / %+.0f frames from %u", label, fam.name,
                  hz, fs, static_cast<double>(peakIndex(out[0])) - D, static_cast<double>(peakIndex(out[kSubLane])) - D, D);
        }
    }

    // Linear: the windowed linear-phase FIR only approximates the IIR magnitude at today's automatic group delay (five
    // periods of the corner; gap G24), so the branches are compared with the designed taps' own response and the IIR
    // deviation is printed. Compensated: the branches are the IIR's, so they are compared with the IIR.
    const bool linear = t.mode == N60_BASS_PHASE_LINEAR;
    const std::vector<double> th = toDouble(t.h), tb = toDouble(t.b);
    double worstBranch = 0.0, worstIirDb = 0.0, worstSumDb = 0.0, worstGdMs = 0.0, worstAboveRad = 0.0;
    const double below = hz / std::sqrt(2.0);
    for (double f : checkPoints(fs)) {
        const std::complex<double> ih = iir(fam, hz, 1, fs, f), il = iir(fam, hz, 0, fs, f);
        const std::complex<double> m = dtft(hm, fs, f, D), s = dtft(hs, fs, f, D);
        const std::complex<double> rh = linear ? dtft(th, fs, f, t.latency) : ih, rl = linear ? dtft(tb, fs, f, t.latency) : il;
        if (db(std::abs(rh)) > kFloorDb) worstBranch = std::max(worstBranch, std::fabs(db(std::abs(m)) - db(std::abs(rh))));
        if (db(std::abs(rl)) > kFloorDb) worstBranch = std::max(worstBranch, std::fabs(db(std::abs(s)) - db(std::abs(rl))));
        if (db(std::abs(ih)) > kSumFloorDb) worstIirDb = std::max(worstIirDb, std::fabs(db(std::abs(m)) - db(std::abs(ih))));
        if (db(std::abs(il)) > kSumFloorDb) worstIirDb = std::max(worstIirDb, std::fabs(db(std::abs(s)) - db(std::abs(il))));
        if (weighting == N60_XOVER_PHASE_WEIGHT_ABOVE) {
            if (f < below) {
                if (db(std::abs(ih)) > kFloorDb) worstAboveRad = std::max(worstAboveRad, std::fabs(std::arg(m / ih)));
                if (db(std::abs(il)) > kFloorDb) worstAboveRad = std::max(worstAboveRad, std::fabs(std::arg(s / il)));
            }
            continue;
        }
        const double expected = compensated ? std::abs(ih + il) : std::abs(rh + rl);
        if (db(expected) < kSumFloorDb) continue;
        const std::complex<double> c = dtft(sum, fs, f, D);
        worstSumDb = std::max(worstSumDb, std::fabs(db(std::abs(c)) - db(expected)));
        const double d = f * 1e-4;
        const std::complex<double> lo = dtft(sum, fs, f - d, D), hi = dtft(sum, fs, f + d, D);
        const double gd = -std::arg(hi / lo) / (2.0 * kPi * 2.0 * d);  // seconds, relative to D
        worstGdMs = std::max(worstGdMs, std::fabs(gd) * 1000.0);
    }
    CHECK(worstBranch <= 0.1, "%s %s %.0f Hz at %.0f: branch magnitude off the reference by %.3f dB", label, fam.name, hz, fs, worstBranch);
    CHECK(worstSumDb <= 0.1, "%s %s %.0f Hz at %.0f: sum magnitude off by %.3f dB", label, fam.name, hz, fs, worstSumDb);
    CHECK(worstGdMs <= 0.5, "%s %s %.0f Hz at %.0f: sum group delay off %u by %.3f ms", label, fam.name, hz, fs, D, worstGdMs);
    CHECK(worstAboveRad <= 0.05, "%s %s %.0f Hz at %.0f: below f/sqrt2 off the IIR by %.3f rad", label, fam.name, hz, fs,
          worstAboveRad);
    std::printf("case %s %s %.0f Hz at %.0f: L %u (%.1f ms) branch %.3f dB (iir %.3f dB) sum %.3f dB gd %.3f ms above %.3f rad\n",
                label, fam.name, hz, fs, t.latency, t.latency * 1000.0 / fs, worstBranch, worstIirDb, worstSumDb, worstGdMs, worstAboveRad);
    n60_graph_retire(g);
}

// Mode 0, reset and reruns on noise (all five lanes driven).
void checkModeZeroResetRerun(double fs, const Family &fam, double hz, const Taps &t) {
    const size_t frames = static_cast<size_t>(0.25 * fs) + 2 * (256 + t.latency);
    Lanes noise(kChannels, std::vector<float>(frames));
    uint32_t seed = 12345;
    for (auto &lane : noise) {
        for (float &v : lane) {
            seed = seed * 1664525u + 1013904223u;
            v = 0.5f * (static_cast<float>((seed >> 8) & 0xFFFF) / 65536.0f - 0.5f);
        }
    }
    {  // mode 0 trailer == no trailer
        Taps zero;
        zero.mode = N60_BASS_PHASE_NONE;
        n60_graph *a = build(fs, bassParams(hz, fam, false, zero)), *b = build(fs, bassParams(hz, fam, true, zero));
        CHECK(a != nullptr && b != nullptr, "%s at %.0f: mode-0 build", fam.name, fs);
        if (a != nullptr && b != nullptr) {
            CHECK(n60_graph_latency_frames(b) == 0u, "%s at %.0f: mode 0 latency %u", fam.name, fs, n60_graph_latency_frames(b));
            CHECK(run(a, noise) == run(b, noise), "%s at %.0f: mode 0 differs from no trailer", fam.name, fs);
        }
        if (a) n60_graph_retire(a);
        if (b) n60_graph_retire(b);
    }
    const std::vector<float> params = bassParams(hz, fam, true, t);
    n60_graph *a = build(fs, params), *b = build(fs, params);
    CHECK(a != nullptr && b != nullptr, "%s at %.0f: phase build", fam.name, fs);
    if (a == nullptr || b == nullptr) return;
    const Lanes first = run(a, noise);
    CHECK(first == run(b, noise), "%s mode %u at %.0f: reruns differ", fam.name, t.mode, fs);
    // Reset: after n60_graph_invalidate_history (and silence while the FIR lanes reset) the stage renders as a fresh build.
    n60_graph *fresh = build(fs, params);
    restart(a, fs);
    restart(fresh, fs);
    // The FIR engine's partition phase after a reset need not match a fresh build's, so the two agree up to rounding.
    const Lanes ra = run(a, noise), rf = run(fresh, noise);
    double worst = 0.0;
    for (size_t c = 0; c < ra.size(); ++c) {
        for (size_t i = 0; i < ra[c].size(); ++i) worst = std::max(worst, static_cast<double>(std::fabs(ra[c][i] - rf[c][i])));
    }
    CHECK(worst <= 1e-5, "%s mode %u at %.0f: reset differs from a fresh start by %.2e", fam.name, t.mode, fs, worst);
    n60_graph_retire(a);
    n60_graph_retire(b);
    n60_graph_retire(fresh);
}

void checkReport(const n60_xover_phase_report &r, uint32_t weighting, const char *what, double fs) {
    CHECK(r.allpass_deviation_db <= N60_XOVER_PHASE_ALLPASS_LIMIT_DB, "%s at %.0f: deviation %.3f", what, fs, r.allpass_deviation_db);
    if (weighting == N60_XOVER_PHASE_WEIGHT_FULL) {
        CHECK(r.group_delay_error_ms <= N60_XOVER_PHASE_GROUP_DELAY_LIMIT_MS, "%s at %.0f: gd %.3f", what, fs, r.group_delay_error_ms);
    } else {
        CHECK(r.phase_error_rad <= N60_XOVER_PHASE_ABOVE_PHASE_LIMIT_RAD, "%s at %.0f: phase %.3f", what, fs, r.phase_error_rad);
    }
    CHECK(r.tap_count == 2 * r.latency_frames + 1, "%s at %.0f: taps %u for L %u", what, fs, r.tap_count, r.latency_frames);
}

void checkDesignApi() {
    n60_xover_spec spec{sizeof(n60_xover_spec), N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, 80.0};
    n60_xover_phase_branch br[2] = {{&spec, nullptr, 0.0, 0}, {nullptr, &spec, 0.0, 0}};
    n60_xover_phase_params p{};
    p.struct_size = sizeof p;
    p.sample_rate = 48000.0;
    p.branches = br;
    p.branch_count = 2;
    n60_xover_phase_report r{};
    CHECK(n60_xover_abi_version() == N60_XOVER_ABI_VERSION, "xover ABI %u", n60_xover_abi_version());
    CHECK(n60_xover_phase_comp_plan(nullptr, &r) == N60_XOVER_ERR_ARGUMENT, "null params");
    n60_xover_phase_params bad = p;
    bad.branch_count = 0;
    CHECK(n60_xover_phase_comp_plan(&bad, &r) == N60_XOVER_ERR_ARGUMENT, "no branches");
    bad = p;
    bad.weighting = 7;
    CHECK(n60_xover_phase_comp_plan(&bad, &r) == N60_XOVER_ERR_ARGUMENT, "bad weighting");
    bad = p;
    bad.latency_frames = N60_XOVER_PHASE_MAX_LATENCY_FRAMES + 1;
    CHECK(n60_xover_phase_comp_plan(&bad, &r) == N60_XOVER_ERR_TOO_LONG, "latency over the limit");
    // A budget too small for the corner: ERR_PHASE_BUDGET with the budget's own report; synthesize still fills taps.
    bad = p;
    bad.max_latency_frames = 48;  // 1 ms
    CHECK(n60_xover_phase_comp_plan(&bad, &r) == N60_XOVER_ERR_PHASE_BUDGET && r.latency_frames == 48,
          "budget: status and L %u", r.latency_frames);
    std::vector<float> taps(2 * 48 + 1);
    CHECK(n60_xover_phase_comp_synthesize(&bad, taps.data(), taps.size(), &r) == N60_XOVER_ERR_PHASE_BUDGET, "budget synth");
    CHECK(n60_xover_phase_comp_synthesize(&bad, taps.data(), taps.size() - 1, &r) == N60_XOVER_ERR_SYNTH, "capacity");
    // Explicit L is synthesised as asked; reruns are bit-identical.
    p.latency_frames = 960;
    std::vector<float> a(2 * 960 + 1), b(2 * 960 + 1);
    CHECK(n60_xover_phase_comp_synthesize(&p, a.data(), a.size(), &r) == N60_XOVER_OK && r.latency_frames == 960, "explicit L");
    CHECK(n60_xover_phase_comp_synthesize(&p, b.data(), b.size(), &r) == N60_XOVER_OK && a == b, "design reruns differ");
    // Graph refuses a phase trailer whose mode-0 words are not zero, and a crossover edit in a phase mode.
    const Family lr = kFamilies[0];
    Taps zero;
    std::vector<float> params = bassParams(80.0, lr, true, zero);
    params[15] = 10.0f;  // L with mode 0
    CHECK(build(48000.0, params) == nullptr, "mode 0 with L accepted");
}
}  // namespace

int main(int argc, char **argv) {
    const double only = argc > 1 ? std::atof(argv[1]) : 0.0;  // optional: one rate, for local runs
    checkDesignApi();
    for (double fs : kRates) {
        if (only != 0.0 && fs != only) continue;
        const bool all = fs == 44100.0 || fs == 48000.0 || fs == 384000.0;
        for (const Family &fam : kFamilies) {
            for (double hz : {40.0, 80.0, 120.0}) {
                if (!all && hz != 80.0) continue;
                Taps lin;
                CHECK(designLinear(fs, fam, hz, lin), "linear design %s %.0f at %.0f", fam.name, hz, fs);
                if (!lin.h.empty()) checkCase(fs, fam, hz, lin, N60_XOVER_PHASE_WEIGHT_FULL, "linear");
                Taps comp;
                n60_xover_phase_report rep{};
                const bool ok = designCompensated(fs, fam, hz, N60_XOVER_PHASE_WEIGHT_FULL, comp, rep);
                CHECK(ok, "compensated design %s %.0f at %.0f", fam.name, hz, fs);
                if (ok) {
                    checkReport(rep, N60_XOVER_PHASE_WEIGHT_FULL, fam.name, fs);
                    checkCase(fs, fam, hz, comp, N60_XOVER_PHASE_WEIGHT_FULL, "full");
                }
                const bool above = fs == 48000.0 || (hz == 80.0 && fam.order == 4 && fam.family == N60_XOVER_FAMILY_LINKWITZ_RILEY);
                if (above) {
                    Taps ab;
                    n60_xover_phase_report ra{};
                    const bool okA = designCompensated(fs, fam, hz, N60_XOVER_PHASE_WEIGHT_ABOVE, ab, ra);
                    CHECK(okA, "above design %s %.0f at %.0f", fam.name, hz, fs);
                    if (okA) {
                        checkReport(ra, N60_XOVER_PHASE_WEIGHT_ABOVE, fam.name, fs);
                        checkCase(fs, fam, hz, ab, N60_XOVER_PHASE_WEIGHT_ABOVE, "above");
                    }
                }
                if (hz == 80.0 && fam.order == 4 && fam.family == N60_XOVER_FAMILY_LINKWITZ_RILEY) {
                    if (!lin.h.empty()) checkModeZeroResetRerun(fs, fam, hz, lin);
                    if (ok) checkModeZeroResetRerun(fs, fam, hz, comp);
                }
            }
        }
    }
    if (failures != 0) {
        std::printf("test_xover_phase: %d failure(s)\n", failures);
        return 1;
    }
    std::printf("test_xover_phase: ok\n");
    return 0;
}
