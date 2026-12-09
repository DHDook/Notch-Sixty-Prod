// E38 S13: dynamics restore (DYN_RESTORE), acoustic reference-lab probe at the eight standard rates.
//
// For each rate the probe renders the slice's synthetic master (1 kHz and pink-noise hits, 1 ms attack, 200 ms decay to
// -60 dB, every 500 ms, over a steady pink bed 24 dB below the hits' peak, stereo) through the core COMPRESSOR (6:1, 1 ms
// attack) and PROTECTION (-1 dB), so the hits are flattened the way a loud master is. That master then goes through one
// DYN_RESTORE stage (default settings, Limiter absent) at Amount 0 (the all-pass reference r, delayed by L) and 25, 50 and
// 100%, rendered in blocks of varying size. Every measurement is independent of the stage and in double precision:
//   - true peak: 4x oversampling with two passes of the shared Kaiser half-band (halfband.hpp), dBTP;
//   - integrated loudness: ITU-R BS.1770-4 (K-weighting from its analogue prototype at any rate, 400 ms blocks with 75%
//     overlap, the -70 LUFS absolute gate and the -10 LU relative gate), LUFS, both lanes;
//   - the ceiling: the largest |y| - max(C, |r|) over the whole render (C = -1 dBFS), linear;
//   - the loudness change: gated BS.1770 loudness of y minus that of r over the last 3 s, against the stage's readback
//     averageLiftDb read at the end of the render;
//   - ultrasonic: Welch power spectra (Hann, 50% overlap) of y and r over the last 6 s summed into 1/3-octave bands
//     from 20 kHz x 2^(k/3) to 20 kHz x 2^((k + 1)/3), wholly above 20 kHz, whose upper edge is below fs / 2; the largest
//     band excess of y over r in dB (0 bands at 44.1 and 48 kHz, where the first band's upper edge is above fs / 2).
// One line per rate and Amount:
//   - punch: the onset-to-sustain ratio of lane 0 (the first 5 ms of each hit against 50 to 150 ms after it, mean in dB
//     over the hits from 1 s on) of y minus that of r;
//   - the top octave: the Welch power of y over r from 8.9 to 17.8 kHz (dB), for the record (the stage's unity band above
//     10 kHz keeps it near 0).
//   case <rate> <amount%> <plr_db> <true_peak_dbtp> <lufs> <ceiling_over> <readback_avg_db> <loud_change_db> <hf_excess_db>
//        <hf_bands> <top_octave_db> <onset_rise_db>
// and, for the same master normalised to a sample peak of -0.009 dBFS (so the ceiling engages), one line per Amount 25, 50
// and 100%:
//   loud <rate> <amount%> <ceiling_over> <readback_ceiling_max_db>
// The Python driver holds the limits.
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "band_split.hpp"
#include "halfband.hpp"
#include "n60/graph.h"

namespace {

const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
const double kPi = 3.14159265358979323846;
const double kC = 0.891250938;  // -1 dBFS
const double kSeconds = 9.0;
const uint32_t kId = 7;
using Vec = std::vector<float>;

struct Noise {
    uint64_t s;
    explicit Noise(uint64_t seed) : s(seed * 2654435761ull + 1) {}
    double next() {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return double((s >> 11) & 0xFFFFFFFFFFFFFull) / double(0x10000000000000ull) * 2.0 - 1.0;
    }
};

// Pink noise, the same analogue signal at every rate (Kellet's filter with its corners kept in Hz), low-passed at 20 kHz
// (LR4) so no rate adds ultrasonic noise; unit RMS.
std::vector<double> pink(double rate, size_t n, uint64_t seed) {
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
        b0 = a0 * b0 + w * 0.0555179;
        b1 = a1 * b1 + w * 0.0750759;
        b2 = a2 * b2 + w * 0.1538520;
        b3 = a3 * b3 + w * 0.3104856;
        b4 = a4 * b4 + w * 0.5329522;
        b5 = -0.7616 * b5 - w * 0.0168980 * k;
        const double x = b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362 * k;
        b6 = w * 0.115926 * k;
        v[i] = n60::bsplit::runBqD(lp, s2, n60::bsplit::runBqD(lp, s1, x));
        s += v[i] * v[i];
    }
    const double g = 1.0 / std::sqrt(s / double(n));
    for (double &x : v) x *= g;
    return v;
}

std::vector<Vec> masterInput(double rate) {
    const size_t n = size_t(rate * kSeconds);
    const std::vector<double> hl = pink(rate, n, 5), hr = pink(rate, n, 7), bl = pink(rate, n, 6), br = pink(rate, n, 8);
    std::vector<Vec> v(2, Vec(n));
    for (size_t i = 0; i < n; ++i) {
        const double th = std::fmod(double(i) / rate, 0.5);
        const double env = std::min(1.0, th / 0.001) * std::exp(-th * 6.907755 / 0.2);
        const double tone = 0.6 * std::sin(2 * kPi * 1000 * th);
        v[0][i] = float(0.5 * (env * (tone + 0.25 * hl[i]) + 0.063 * 0.25 * bl[i]));
        v[1][i] = float(0.5 * (env * (tone + 0.25 * hr[i]) + 0.063 * 0.25 * br[i]));
    }
    return v;
}

n60_stage_desc stage(uint32_t kind, uint32_t id, const float *p, uint32_t count, uint64_t mask) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = kind;
    s.stageId = id;
    s.laneA = mask ? 0 : N60_LANE_ALL;
    s.laneMask = mask;
    s.params = p;
    s.paramCount = count;
    return s;
}

// Renders `in` through the stages in blocks of varying size; optionally reads the restore stage at the end.
std::vector<Vec> render(double rate, const n60_stage_desc *stages, uint32_t count, const std::vector<Vec> &in,
                        n60_restore_readback *back, size_t *latency = nullptr) {
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 1024;
    d.inputChannels = d.outputChannels = 2;
    d.stages = stages;
    d.stageCount = count;
    n60_graph *g = nullptr;
    const size_t n = in[0].size();
    std::vector<Vec> out(2, Vec(n, 0.0f));
    if (n60_graph_build(&d, &g) != N60_STATUS_OK || g == nullptr) {
        std::fprintf(stderr, "build failed at %.0f\n", rate);
        return out;
    }
    for (size_t off = 0, k = 0; off < n; ++k) {
        const uint32_t c = uint32_t(std::min<size_t>(n - off, 64 + (k * 397u) % 961u));
        const float *ip[2] = {in[0].data() + off, in[1].data() + off};
        float *op[2] = {out[0].data() + off, out[1].data() + off};
        n60_graph_process(g, ip, op, c);
        off += c;
    }
    if (latency) *latency = n60_graph_latency_frames(g);
    if (back) {
        std::memset(back, 0, sizeof *back);
        back->structSize = sizeof *back;
        n60_graph_read_restore(g, kId, back);
    }
    n60_graph_retire(g);
    return out;
}

Vec up2(const Vec &x) {
    float h[2 * n60::kHalfbandK];
    n60::halfbandOddTaps(h);
    const long K = long(n60::kHalfbandK), n = long(x.size());
    Vec y(2 * x.size());
    for (long i = 0; i < n; ++i) {
        y[size_t(2 * i)] = x[size_t(i)];
        double s = 0.0;
        for (long j = 0; j < 2 * K; ++j) {
            const long at = i + K - j;
            if (at >= 0 && at < n) s += double(h[j]) * x[size_t(at)];
        }
        y[size_t(2 * i + 1)] = float(2.0 * s);
    }
    return y;
}

double truePeakDb(const std::vector<Vec> &x) {
    double m = 0.0;
    for (const Vec &lane : x) {
        const Vec u = up2(up2(lane));
        for (size_t i = 256; i + 256 < u.size(); ++i) m = std::max(m, double(std::fabs(u[i])));
    }
    return 20.0 * std::log10(std::max(m, 1e-30));
}

// BS.1770-4 K-weighting at any rate: the two stages' analogue prototypes (high shelf f0 1681.974 Hz, +3.99984 dB,
// Q 0.7071753; high-pass f0 38.13547 Hz, Q 0.5003270) through the bilinear transform with pre-warping, which reproduces
// the 48 kHz coefficients printed in the recommendation.
struct Biquad {
    double b0, b1, b2, a1, a2, z1 = 0, z2 = 0;
    double run(double x) {
        const double y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }
};
void kWeighting(double rate, Biquad &shelf, Biquad &hp) {
    {
        const double f0 = 1681.974450955533, G = 3.999843853973347, Q = 0.7071752369554196;
        const double K = std::tan(kPi * f0 / rate), Vh = std::pow(10.0, G / 20.0), Vb = std::pow(Vh, 0.4996667741545416);
        const double a0 = 1.0 + K / Q + K * K;
        shelf.b0 = (Vh + Vb * K / Q + K * K) / a0;
        shelf.b1 = 2.0 * (K * K - Vh) / a0;
        shelf.b2 = (Vh - Vb * K / Q + K * K) / a0;
        shelf.a1 = 2.0 * (K * K - 1.0) / a0;
        shelf.a2 = (1.0 - K / Q + K * K) / a0;
    }
    {
        const double f0 = 38.13547087602444, Q = 0.5003270373238773;
        const double K = std::tan(kPi * f0 / rate), a0 = 1.0 + K / Q + K * K;
        hp.b0 = 1.0 / a0;
        hp.b1 = -2.0 / a0;
        hp.b2 = 1.0 / a0;
        hp.a1 = 2.0 * (K * K - 1.0) / a0;
        hp.a2 = (1.0 - K / Q + K * K) / a0;
    }
}

// Gated integrated loudness (LUFS) of both lanes (weights 1) over [from, to).
double loudness(double rate, const std::vector<Vec> &x, size_t from, size_t to) {
    const size_t n = to - from;
    std::vector<double> z(n, 0.0);
    for (const Vec &lane : x) {
        Biquad s{}, h{};
        kWeighting(rate, s, h);
        for (size_t i = 0; i < n; ++i) {
            const double v = h.run(s.run(double(lane[from + i])));
            z[i] += v * v;
        }
    }
    const size_t block = size_t(std::lround(0.4 * rate)), step = size_t(std::lround(0.1 * rate));
    std::vector<double> power;
    for (size_t at = 0; at + block <= n; at += step) {
        double s = 0.0;
        for (size_t i = at; i < at + block; ++i) s += z[i];
        power.push_back(s / double(block));
    }
    auto lufs = [](double p) { return -0.691 + 10.0 * std::log10(std::max(p, 1e-30)); };
    double sum = 0.0;
    size_t count = 0;
    for (double p : power)
        if (lufs(p) > -70.0) { sum += p; ++count; }
    if (count == 0) return -200.0;
    const double relative = lufs(sum / double(count)) - 10.0;
    sum = 0.0;
    count = 0;
    for (double p : power)
        if (lufs(p) > -70.0 && lufs(p) > relative) { sum += p; ++count; }
    return count ? lufs(sum / double(count)) : -200.0;
}

void fft(std::vector<std::complex<double>> &a) {
    const size_t n = a.size();
    for (size_t i = 1, j = 0; i < n; ++i) {
        size_t bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) std::swap(a[i], a[j]);
    }
    for (size_t len = 2; len <= n; len <<= 1) {
        const double ang = -2.0 * kPi / double(len);
        for (size_t i = 0; i < n; i += len)
            for (size_t k = 0; k < len / 2; ++k) {
                const std::complex<double> w(std::cos(ang * double(k)), std::sin(ang * double(k)));
                const std::complex<double> u = a[i + k], v = a[i + k + len / 2] * w;
                a[i + k] = u + v;
                a[i + k + len / 2] = u - v;
            }
    }
}

// Welch power spectrum (Hann, 50% overlap, both lanes summed) over [from, to) with segment length m.
std::vector<double> welch(const std::vector<Vec> &x, size_t from, size_t to, size_t m) {
    std::vector<double> p(m / 2 + 1, 0.0);
    std::vector<std::complex<double>> a(m);
    for (const Vec &lane : x)
        for (size_t at = from; at + m <= to; at += m / 2) {
            for (size_t i = 0; i < m; ++i) {
                const double w = 0.5 - 0.5 * std::cos(2.0 * kPi * double(i) / double(m));
                a[i] = std::complex<double>(w * double(lane[at + i]), 0.0);
            }
            fft(a);
            for (size_t k = 0; k <= m / 2; ++k) p[k] += std::norm(a[k]);
        }
    return p;
}

void runRate(double rate) {
    const std::vector<Vec> x = masterInput(rate);
    const size_t n = x[0].size();
    const float comp[10] = {-30, 6, 0, 1, 100, 0, 0, 0, 0, 1};
    const float prot[7] = {1, -1, 1, 50, 1, 0, 1};
    const n60_stage_desc mastering[2] = {stage(N60_STAGE_COMPRESSOR, 3, comp, 10, 0), stage(N60_STAGE_PROTECTION, 9, prot, 7, 0)};
    size_t lm = 0, lr = 0;
    const std::vector<Vec> m = render(rate, mastering, 2, x, nullptr, &lm);

    // Attacks and Contrast as the v63 fields (Attacks -1..1, negative = Soften; Contrast 0..1).
    auto restoreAC = [&](float attacks, float contrast, n60_restore_readback *back, const std::vector<Vec> &in) {
        n60_restore_settings s;
        std::memset(&s, 0, sizeof s);
        s.structSize = sizeof s;
        n60_restore_default_settings(&s);
        s.attacks = attacks;
        s.contrast = contrast;
        float p[N60_RESTORE_PARAM_COUNT];
        if (n60_restore_build_params(&s, rate, p, N60_RESTORE_PARAM_COUNT, nullptr) != N60_STATUS_OK)
            std::fprintf(stderr, "params failed at %.0f\n", rate);
        const n60_stage_desc st[1] = {stage(N60_STAGE_DYN_RESTORE, kId, p, N60_RESTORE_PARAM_COUNT, 0x3)};
        return render(rate, st, 1, in, back, &lr);
    };
    // The retired Amount at Character 0.5 in the v63 fields: Attacks = amount, Contrast = amount / 10 (a Punch-led setting, as the PLR acceptance needs).
    auto restore = [&](float amount, n60_restore_readback *back, const std::vector<Vec> &in) { return restoreAC(amount, amount * 0.1f, back, in); };
    const std::vector<Vec> r = restore(0.0f, nullptr, m);
    const size_t tail3 = n - size_t(3.0 * rate), tail6 = n - size_t(6.0 * rate);
    const double lufsR3 = loudness(rate, r, tail3, n);
    size_t seg = 1;
    while (seg < size_t(rate / 8.0)) seg <<= 1;
    const std::vector<double> pr = welch(r, tail6, n, seg);
    // Onset-to-sustain ratio of lane 0: the first 5 ms of each hit against 50-150 ms after it, mean in dB over the hits
    // from 1 s on, at the hits' output time (the mastering and restore latencies).
    auto onset = [&](const Vec &y) {
        double sum = 0.0;
        int count = 0;
        auto rms = [&](double a, double b) {
            const size_t i0 = size_t(a * rate) + lm + lr, i1 = size_t(b * rate) + lm + lr;
            double e = 0.0;
            for (size_t i = i0; i < i1; ++i) e += double(y[i]) * y[i];
            return std::sqrt(e / double(i1 - i0));
        };
        for (double t = 1.0; t + 0.5 < kSeconds; t += 0.5, ++count)
            sum += 20.0 * std::log10(rms(t, t + 0.005) / std::max(rms(t + 0.05, t + 0.15), 1e-30));
        return sum / double(count);
    };
    // Power of a 1/3-octave group [lo, hi) Hz in a Welch spectrum.
    auto bandPower = [&](const std::vector<double> &p, double lo, double hi) {
        double e = 0.0;
        for (size_t b = size_t(std::ceil(lo * double(seg) / rate)); b <= size_t(std::floor(hi * double(seg) / rate)); ++b) e += p[b];
        return e;
    };
    const double onsetR = onset(r[0]);
    const int amounts[4] = {0, 25, 50, 100};
    for (int amount : amounts) {
        n60_restore_readback back;
        const std::vector<Vec> y = amount == 0 ? r : restore(float(amount) / 100.0f, &back, m);
        if (amount == 0) back.averageLiftDb = 0.0f;
        double over = -1.0;
        for (size_t c = 0; c < 2; ++c)
            for (size_t i = 0; i < n; ++i)
                over = std::max(over, double(std::fabs(y[c][i])) - std::max(kC, double(std::fabs(r[c][i]))));
        const double tp = truePeakDb(y), lufs = loudness(rate, y, 0, n);
        const double change = loudness(rate, y, tail3, n) - lufsR3;
        const std::vector<double> py = welch(y, tail6, n, seg);
        double excess = -200.0;
        int bands = 0;
        // The lift of the audible top octave (8.9 to 17.8 kHz), for the record.
        const double top = 10.0 * std::log10(std::max(bandPower(py, 8909.0, 17818.0), 1e-300) / std::max(bandPower(pr, 8909.0, 17818.0), 1e-300));
        for (int k = 0;; ++k) {
            const double lo = 20000.0 * std::pow(2.0, k / 3.0), hi = lo * std::pow(2.0, 1.0 / 3.0);
            if (hi >= 0.5 * rate) break;
            const double ey = bandPower(py, lo, hi), er = bandPower(pr, lo, hi);
            excess = std::max(excess, 10.0 * std::log10(std::max(ey, 1e-300) / std::max(er, 1e-300)));
            ++bands;
        }
        std::printf("case %.0f %d %.4f %.4f %.4f %.6f %.4f %.4f %.4f %d %.4f %.4f\n", rate, amount, tp - lufs, tp, lufs, over,
                    double(back.averageLiftDb), change, bands ? excess : 0.0, bands, top, onset(y[0]) - onsetR);
        std::fflush(stdout);
    }
    // Soften (Attacks -100%) and a Contrast-led setting (Contrast 100%, Attacks 10%), E38 G61: the same measurements.
    struct Mode { const char *name; float attacks, contrast; };
    const Mode modes[2] = {{"soften", -1.0f, 0.0f}, {"contrast", 0.1f, 1.0f}};
    for (const Mode &md : modes) {
        n60_restore_readback back;
        const std::vector<Vec> y = restoreAC(md.attacks, md.contrast, &back, m);
        double over = -1.0;
        for (size_t c = 0; c < 2; ++c)
            for (size_t i = 0; i < n; ++i)
                over = std::max(over, double(std::fabs(y[c][i])) - std::max(kC, double(std::fabs(r[c][i]))));
        const double tp = truePeakDb(y), lufs = loudness(rate, y, 0, n);
        const double change = loudness(rate, y, tail3, n) - lufsR3;
        std::printf("mode %s %.0f %.6f %.4f %.4f %.4f %.4f %.4f\n", md.name, rate, over, double(back.averageLiftDb), change, onset(y[0]) - onsetR,
                    tp - lufs, double(back.liftMaxDb[0] + back.liftMaxDb[1] + back.liftMaxDb[2]));
        std::fflush(stdout);
    }
    // The same master normalised to a sample peak of -0.009 dBFS (above C), so the lifted onsets run into the ceiling.
    double peak = 0.0;
    for (const Vec &lane : m)
        for (float v : lane) peak = std::max(peak, double(std::fabs(v)));
    std::vector<Vec> loud = m;
    const double g = 0.999 / std::max(peak, 1e-30);
    for (Vec &lane : loud)
        for (float &v : lane) v = float(double(v) * g);
    const std::vector<Vec> rl = restore(0.0f, nullptr, loud);
    for (int amount : {25, 50, 100}) {
        n60_restore_readback back;
        const std::vector<Vec> y = restore(float(amount) / 100.0f, &back, loud);
        double over = -1.0;
        for (size_t c = 0; c < 2; ++c)
            for (size_t i = 0; i < n; ++i)
                over = std::max(over, double(std::fabs(y[c][i])) - std::max(kC, double(std::fabs(rl[c][i]))));
        std::printf("loud %.0f %d %.6f %.4f\n", rate, amount, over, double(back.ceilingMaxDb));
        std::fflush(stdout);
    }
}

}  // namespace

int main() {
    for (double rate : kRates) runRate(rate);
    return 0;
}
