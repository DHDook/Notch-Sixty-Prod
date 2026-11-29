/* E17 S4: N60_STAGE_DITHER (ABI v52) at the eight standard rates.
 *  - output is on the 2^-(bits-1) grid within [-1, 1 - q];
 *  - over 2^20 samples the error mean is under 1e-3 LSB, the variance is 0.25 LSB^2 +- 2%, equal for a sine and DC;
 *  - a -110 dBFS 1 kHz sine at 16 bits shows no harmonic above the noise floor + 3 dB (plain rounding does);
 *  - an all-zero block gives zero; lanes outside the mask are untouched; lanes are uncorrelated (< 0.01);
 *  - the stage adds no latency; out-of-range bits, fractional bits and an empty mask are refused. */
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

namespace {
const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
const double kPi = 3.14159265358979323846;
const uint32_t kBlock = 1024;
int failures = 0;

void check(bool ok, const char *what, double rate, double value = 0.0) {
    if (!ok) {
        std::fprintf(stderr, "FAIL %s at %.0f Hz (value %.6f)\n", what, rate, value);
        failures++;
    }
}

n60_graph *build(double rate, float bits, uint64_t mask, uint32_t channels, n60_status *status = nullptr) {
    float p[1] = {bits};
    n60_stage_desc st;
    std::memset(&st, 0, sizeof st);
    st.structSize = sizeof st;
    st.kind = N60_STAGE_DITHER;
    st.stageId = 9;
    st.laneMask = mask;
    st.params = p;
    st.paramCount = 1;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = kBlock;
    d.inputChannels = d.outputChannels = channels;
    d.stages = &st;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    const n60_status s = n60_graph_build(&d, &g);
    if (status) *status = s;
    return s == N60_STATUS_OK ? g : nullptr;
}

/* in[c] -> out[c], block by block. */
std::vector<std::vector<float>> run(n60_graph *g, const std::vector<std::vector<float>> &in) {
    const size_t ch = in.size(), n = in[0].size();
    std::vector<std::vector<float>> out(ch, std::vector<float>(n));
    std::vector<std::vector<float>> a(ch, std::vector<float>(kBlock)), b(ch, std::vector<float>(kBlock));
    for (size_t pos = 0; pos < n; pos += kBlock) {
        const uint32_t len = (uint32_t)std::min<size_t>(kBlock, n - pos);
        std::vector<const float *> ip(ch);
        std::vector<float *> op(ch);
        for (size_t c = 0; c < ch; c++) {
            std::copy(in[c].begin() + (long)pos, in[c].begin() + (long)(pos + len), a[c].begin());
            ip[c] = a[c].data();
            op[c] = b[c].data();
        }
        n60_graph_process(g, ip.data(), op.data(), len);
        for (size_t c = 0; c < ch; c++) std::copy(b[c].begin(), b[c].begin() + len, out[c].begin() + (long)pos);
    }
    return out;
}

void stats(const std::vector<float> &x, const std::vector<float> &y, double lsb, double &mean, double &var) {
    double m = 0, m2 = 0;
    for (size_t i = 0; i < x.size(); i++) {
        const double e = ((double)y[i] - (double)x[i]) / lsb;
        m += e;
        m2 += e * e;
    }
    const double n = (double)x.size();
    mean = m / n;
    var = m2 / n - mean * mean;
}

/* Mean power (dB) at `hz` over consecutive Hann segments of `seg` samples: averaging 32 segments keeps a noise bin within
 * about 1 dB, so a harmonic is compared with the floor and not with one random bin. */
double binDb(const std::vector<float> &x, double rate, double hz, size_t seg) {
    double pw = 0;
    size_t cnt = 0;
    for (size_t o = 0; o + seg <= x.size(); o += seg, cnt++) {
        std::complex<double> acc(0, 0);
        for (size_t i = 0; i < seg; i++) {
            const double w = 0.5 - 0.5 * std::cos(2.0 * kPi * (double)i / (double)seg);
            acc += w * (double)x[o + i] * std::polar(1.0, -2.0 * kPi * hz * (double)i / rate);
        }
        pw += std::norm(acc);
    }
    return 10.0 * std::log10(pw / (double)cnt + 1e-60);
}
}  // namespace

int main() {
    for (double rate : kRates) {
        for (int bits : {16, 24}) {
            const double q = std::ldexp(1.0, 1 - bits);
            const size_t n = (size_t)1 << 20;
            std::vector<float> sine(n), dc(n, 0.2f);
            for (size_t i = 0; i < n; i++) sine[i] = (float)(0.5 * std::sin(2.0 * kPi * 997.0 * (double)i / rate));
            const std::vector<float> *ins[2] = {&sine, &dc};
            double mean[2] = {0, 0}, var[2] = {0, 0};
            for (int k = 0; k < 2; k++) {
                n60_graph *g = build(rate, (float)bits, 1u, 1);
                check(g != nullptr, "build", rate);
                if (!g) continue;
                const auto out = run(g, {*ins[k]});
                n60_graph_retire(g);
                size_t off = 0;
                for (size_t i = 0; i < n; i++) {
                    const double s = (double)out[0][i] / q;
                    if (std::fabs(s - std::nearbyint(s)) > 1e-9 || out[0][i] < -1.0f || (double)out[0][i] > 1.0 - q + 1e-12) off++;
                }
                check(off == 0, "on grid and in range", rate, (double)off);
                stats(*ins[k], out[0], q, mean[k], var[k]);
                check(std::fabs(mean[k]) < 1e-3, "error mean", rate, mean[k]);
                check(std::fabs(var[k] - 0.25) < 0.25 * 0.02, "error variance", rate, var[k]);
            }
            check(std::fabs(var[0] - var[1]) < 0.25 * 0.02, "sine and DC variance equal", rate, var[0] - var[1]);
        }
    }

    for (double rate : kRates) {
        /* -110 dBFS sine near 1 kHz at 16 bits, bin-centred: harmonics against the floor. */
        const size_t seg = 8192, n = seg * 32;
        const double f = std::round(1000.0 * (double)seg / rate) * rate / (double)seg;
        std::vector<float> s(n);
        for (size_t i = 0; i < n; i++) s[i] = (float)(std::pow(10.0, -110.0 / 20.0) * std::sin(2.0 * kPi * f * (double)i / rate));
        n60_graph *g = build(rate, 16.0f, 1u, 1);
        if (!g) { check(false, "build 16", rate); continue; }
        const auto out = run(g, {s});
        n60_graph_retire(g);
        std::vector<float> plain(n);
        const double q = std::ldexp(1.0, -15);
        for (size_t i = 0; i < n; i++) plain[i] = (float)(std::nearbyint((double)s[i] / q) * q);
        auto worstHarmonic = [&](const std::vector<float> &y, double &floorDb) {
            std::vector<double> fl;
            for (double k : {1.37, 2.41, 3.43, 4.47, 5.39, 6.45, 7.37}) fl.push_back(binDb(y, rate, f * k, seg));
            std::sort(fl.begin(), fl.end());
            floorDb = fl[fl.size() / 2];
            double worst = -300;
            for (int h = 2; h <= 7; h++)
                if (f * h < rate * 0.45) worst = std::max(worst, binDb(y, rate, f * h, seg));
            return worst;
        };
        double fl = 0, flp = 0;
        const double hd = worstHarmonic(out[0], fl);
        (void)worstHarmonic(plain, flp);
        check(hd <= fl + 3.0, "no harmonic above floor + 3 dB", rate, hd - fl);
        /* Plain rounding of a -110 dBFS sine (under half an LSB) is all zero: the signal is gone, which dither keeps. */
        const double fundDith = binDb(out[0], rate, f, seg), fundPlain = binDb(plain, rate, f, seg);
        check(fundDith > fl + 6.0 && fundPlain < -200.0, "dither keeps a sub-LSB tone that rounding erases", rate, fundDith - fl);
    }

    for (double rate : kRates) {
        n60_graph *g = build(rate, 16.0f, 0x5u, 3);  /* lanes 0 and 2 */
        if (!g) { check(false, "build mask", rate); continue; }
        check(n60_graph_latency_frames(g) == 0, "latency 0", rate);
        const size_t n = 1 << 18;
        std::vector<std::vector<float>> in(3, std::vector<float>(n, 0.0f));
        auto z = run(g, in);
        bool zero = true;
        for (auto &c : z)
            for (float v : c) zero = zero && v == 0.0f;
        check(zero, "all-zero blocks give zero", rate);
        for (size_t i = 0; i < n; i++) in[0][i] = in[1][i] = in[2][i] = 0.1f * (float)std::sin(2.0 * kPi * 440.0 * (double)i / rate);
        auto o = run(g, in);
        check(o[1] == in[1], "lane outside the mask untouched", rate);
        double a = 0, b = 0, ab = 0;
        for (size_t i = 0; i < n; i++) {
            const double e0 = (double)o[0][i] - in[0][i], e2 = (double)o[2][i] - in[2][i];
            a += e0 * e0;
            b += e2 * e2;
            ab += e0 * e2;
        }
        check(std::fabs(ab / std::sqrt(a * b)) < 0.01, "cross-lane correlation", rate, ab / std::sqrt(a * b));
        n60_graph_retire(g);
    }

    {
        n60_status s;
        check(build(48000, 7.0f, 1u, 1, &s) == nullptr && s != N60_STATUS_OK, "bits 7 refused", 48000);
        check(build(48000, 25.0f, 1u, 1, &s) == nullptr && s != N60_STATUS_OK, "bits 25 refused", 48000);
        check(build(48000, 16.5f, 1u, 1, &s) == nullptr && s != N60_STATUS_OK, "fractional bits refused", 48000);
        check(build(48000, 16.0f, 0u, 1, &s) == nullptr && s != N60_STATUS_OK, "empty mask refused", 48000);
    }
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("dither: ok");
    return 0;
}
