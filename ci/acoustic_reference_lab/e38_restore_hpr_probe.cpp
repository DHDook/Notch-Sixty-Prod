// E38 S18: HPR dynamics restore (DYN_RESTORE_HPR), acoustic reference-lab probe at the eight standard rates.
//
// Per rate it renders one stereo DYN_RESTORE_HPR stage (default corners and Link) on two synthetic masters defined in
// continuous time, measured independently of the stage and in double precision:
//   - hits: seeded white-noise bursts (0.3 ms attack, 8 ms decay, plus a 150 Hz thump) every 300 ms over a steady tone bed;
//   - steps: steady partials whose level rises 9 dB after 6 s.
// Lines (the Python driver holds the limits):
//   exact <rate> <bad_samples>                 Attacks 0 and Contrast 0 against the input delayed by the reported latency
//   onset <rate> <attacks> <rise_db> <over>    onset-to-sustain ratio (first 5 ms of each hit against 50 to 150 ms after, lane 0,
//                                              mean dB over hits 4..8) of y minus that of the delayed input; `over` is the
//                                              largest |y| - max(C, |r|) (C = -1 dBFS), for Attacks +1, +0.5 and -1
//   hot <rate> <over> <readback_ceiling_max>   a 0.97-peak master at Attacks 1, Contrast 1, Range 12, bands 150%
//   contrast <rate> <contrast> <change_db> <readback_gc_db>   RMS change of y over r over the last 2 s of the steps master
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

namespace {
using Vec = std::vector<float>;
constexpr double kPi = 3.14159265358979323846;
constexpr double kC = 0.891250938;

Vec hits(double rate, double seconds, double amp) {
    const size_t n = size_t(rate * seconds);
    Vec v(n);
    uint64_t r = 99;
    for (size_t i = 0; i < n; ++i) {
        r ^= r << 13; r ^= r >> 7; r ^= r << 17;
        const double w = double((r >> 11) & 0xFFFFFFFFFFFFFull) / double(0x10000000000000ull) * 2.0 - 1.0;
        const double t = double(i) / rate, th = std::fmod(t, 0.3);
        const double env = std::min(1.0, th / 0.0003) * std::exp(-th / 0.008);
        v[i] = float(amp * (env * (0.6 * w + 0.4 * std::sin(2 * kPi * 150 * th)) + 0.1 * std::sin(2 * kPi * 440 * t) + 0.07 * std::sin(2 * kPi * 1320 * t)));
    }
    return v;
}
Vec steps(double rate, double seconds, double amp) {
    const size_t n = size_t(rate * seconds);
    Vec v(n);
    for (size_t i = 0; i < n; ++i) {
        const double t = double(i) / rate, g = t >= 6.0 ? std::pow(10.0, 9.0 / 20.0) : 1.0;
        v[i] = float(amp * g * (0.5 * std::sin(2 * kPi * 220 * t) + 0.3 * std::sin(2 * kPi * 880 * t) + 0.2 * std::sin(2 * kPi * 2400 * t)));
    }
    return v;
}

struct Out { std::vector<Vec> y; size_t latency; n60_restore_readback rb; };

Out render(double rate, const n60_restore_hpr_settings &s, const Vec &in) {
    float p[N60_RESTORE_HPR_PARAM_COUNT];
    uint32_t cnt = 0;
    if (n60_restore_hpr_build_params(&s, rate, p, N60_RESTORE_HPR_PARAM_COUNT, &cnt) != N60_STATUS_OK) { std::fprintf(stderr, "params\n"); std::exit(2); }
    n60_stage_desc st{};
    st.structSize = sizeof st;
    st.kind = N60_STAGE_DYN_RESTORE_HPR;
    st.stageId = 1;
    st.laneMask = 3;
    st.params = p;
    st.paramCount = cnt;
    n60_graph_desc d{};
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 512;
    d.inputChannels = d.outputChannels = 2;
    d.stages = &st;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    if (n60_graph_build(&d, &g) != N60_STATUS_OK) { std::fprintf(stderr, "build\n"); std::exit(2); }
    Out o;
    o.latency = n60_graph_latency_frames(g);
    o.y.assign(2, Vec(in.size()));
    for (size_t off = 0, k = 0; off < in.size(); ++k) {
        const uint32_t c = uint32_t(std::min<size_t>(in.size() - off, 64 + (k * 131) % 449));
        const float *ip[2] = {in.data() + off, in.data() + off};
        float *op[2] = {o.y[0].data() + off, o.y[1].data() + off};
        n60_graph_process(g, ip, op, c);
        off += c;
    }
    std::memset(&o.rb, 0, sizeof o.rb);
    o.rb.structSize = sizeof o.rb;
    n60_graph_read_restore(g, 1, &o.rb);
    n60_graph_retire(g);
    return o;
}

double db(double x) { return 20.0 * std::log10(std::max(x, 1e-30)); }
double onsetRatio(const Vec &x, size_t shift, double rate) {
    double sum = 0.0;
    int n = 0;
    for (int h = 4; h <= 8; ++h) {
        const size_t a = size_t(0.3 * h * rate) + shift;
        double pk = 0.0, ss = 0.0;
        for (size_t i = a; i < a + size_t(0.005 * rate); ++i) pk = std::max(pk, double(std::fabs(x[i])));
        const size_t b0 = a + size_t(0.05 * rate), b1 = a + size_t(0.15 * rate);
        for (size_t i = b0; i < b1; ++i) ss += double(x[i]) * x[i];
        sum += db(pk) - db(std::sqrt(ss / double(b1 - b0)));
        ++n;
    }
    return sum / n;
}
double overOf(const Vec &y, const Vec &x, size_t L) {
    double over = -1.0;
    for (size_t i = L; i < y.size(); ++i) over = std::max(over, double(std::fabs(y[i])) - std::max(kC, double(std::fabs(x[i - L]))));
    return over;
}
double rmsTail(const Vec &v, size_t from, size_t to) {
    double s = 0.0;
    for (size_t i = from; i < to; ++i) s += double(v[i]) * v[i];
    return std::sqrt(s / double(to - from));
}
}  // namespace

int main() {
    const double rates[8] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        n60_restore_hpr_settings s{};
        s.structSize = sizeof s;
        n60_restore_hpr_default_settings(&s);
        const Vec m = hits(rate, 3.0, 0.4);
        {
            n60_restore_hpr_settings z = s;
            z.attacks = 0.0f;
            z.contrast = 0.0f;
            const Out o = render(rate, z, m);
            size_t bad = 0;
            for (size_t i = 0; i < m.size(); ++i) if (o.y[0][i] != (i >= o.latency ? m[i - o.latency] : 0.0f)) ++bad;
            std::printf("exact %.0f %zu\n", rate, bad);
        }
        for (float a : {1.0f, 0.5f, -1.0f}) {
            n60_restore_hpr_settings z = s;
            z.attacks = a;
            z.contrast = 0.0f;
            const Out o = render(rate, z, m);
            const double rise = onsetRatio(o.y[0], 0, rate) - onsetRatio(m, 0, rate);
            // y is delayed by L: measure on the delayed grid.
            double sum = 0.0;
            int n = 0;
            (void)rise;
            for (int h = 4; h <= 8; ++h) {
                const size_t a0 = size_t(0.3 * h * rate);
                double pkY = 0.0, pkX = 0.0, sy = 0.0, sx = 0.0;
                for (size_t i = a0; i < a0 + size_t(0.005 * rate); ++i) { pkY = std::max(pkY, double(std::fabs(o.y[0][i + o.latency]))); pkX = std::max(pkX, double(std::fabs(m[i]))); }
                const size_t b0 = a0 + size_t(0.05 * rate), b1 = a0 + size_t(0.15 * rate);
                for (size_t i = b0; i < b1; ++i) { sy += double(o.y[0][i + o.latency]) * o.y[0][i + o.latency]; sx += double(m[i]) * m[i]; }
                sum += (db(pkY) - db(std::sqrt(sy / double(b1 - b0)))) - (db(pkX) - db(std::sqrt(sx / double(b1 - b0))));
                ++n;
            }
            std::printf("onset %.0f %.1f %.4f %.8f\n", rate, a, sum / n, overOf(o.y[0], m, o.latency));
        }
        {
            n60_restore_hpr_settings z = s;
            z.attacks = 1.0f;
            z.contrast = 1.0f;
            z.rangeDb = 12.0f;
            for (float &b : z.bandAmountPercent) b = 150.0f;
            const Vec hot = hits(rate, 2.0, 0.97);
            const Out o = render(rate, z, hot);
            std::printf("hot %.0f %.8f %.4f\n", rate, overOf(o.y[0], hot, o.latency), o.rb.ceilingMaxDb);
        }
        {
            const Vec st = steps(rate, 9.0, 0.1);
            for (float c : {0.0f, 1.0f}) {
                n60_restore_hpr_settings z = s;
                z.attacks = 0.0f;
                z.contrast = c;
                const Out o = render(rate, z, st);
                const size_t to = st.size(), from = to - size_t(2.0 * rate);
                const double change = db(rmsTail(o.y[0], from + o.latency, to)) - db(rmsTail(st, from, to - o.latency));
                std::printf("contrast %.0f %.1f %.4f %.4f\n", rate, c, change, o.rb.contrastGainDb);
            }
        }
        std::fflush(stdout);
    }
    return 0;
}
