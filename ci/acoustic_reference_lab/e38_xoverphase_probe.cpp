// E38 S8: crossover phase modes in BASS_MGMT, acoustic reference-lab probe (stereo plus sub, eight standard rates).
//
// For each rate the probe builds a four-lane graph (L and R mains, sub lane 2, LFE lane 3) with one BASS_MGMT stage at an
// 80 Hz Linkwitz-Riley 24 dB/octave split, once per phase mode: 0 (IIR, no trailer), 1 (linear: high-pass and low-pass
// FIRs from n60_xover_fir_synthesize at one group delay), 2 Full and 2 Above f (compensated: the shared all-pass from
// n60_xover_phase_comp_synthesize over the high-pass and low-pass branches). An impulse on L is rendered in blocks of
// varying size and the main plus sub outputs are measured independently by direct DFT at 1/24-octave points from 20 Hz
// to 0.45 fs: the largest |20 log10 |sum|| (the acoustic sum at the listening seat, ideally flat), the largest group
// delay error of the sum against the stage's reported latency, and, for Above f, the main branch's largest phase error
// below f / sqrt(2) against the IIR high-pass delayed by the latency. The sum's impulse peak gives the measured delay.
// One line per rate and mode:
//   case <rate> <mode> <weighting> <reported_latency> <measured_peak> <sum_dev_db> <gd_err_ms> <above_rad> <mode0_gd_ms>
// mode0_gd_ms is the IIR sum's largest group delay (the phase the modes remove). The Python driver holds the limits.
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"
#include "n60/xover.h"

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;
static const double kSplitHz = 80.0;
static const uint32_t kBlock = 512, kLanes = 4;

struct Taps {
    uint32_t mode = 0, latency = 0;
    std::vector<float> h, b;
};

static bool designLinear(double fs, const n60_xover_spec &spec, Taps &t) {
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
    return n60_xover_fir_synthesize(&p, t.b.data(), t.b.size(), nullptr, 0, &rb) == N60_XOVER_OK &&
           rb.full_tap_count == r.full_tap_count;
}

static bool designCompensated(double fs, const n60_xover_spec &spec, uint32_t weighting, Taps &t) {
    n60_xover_phase_branch br[2] = {{&spec, nullptr, 0.0, 0}, {nullptr, &spec, 0.0, 0}};
    n60_xover_phase_params p{};
    p.struct_size = sizeof p;
    p.sample_rate = fs;
    p.branches = br;
    p.branch_count = 2;
    p.weighting = weighting;
    p.above_hz = spec.corner_hz;
    n60_xover_phase_report rep{};
    if (n60_xover_phase_comp_plan(&p, &rep) != N60_XOVER_OK) return false;
    t.mode = N60_BASS_PHASE_COMPENSATED;
    t.latency = rep.latency_frames;
    t.h.assign(rep.tap_count, 0.0f);
    if (n60_xover_phase_comp_synthesize(&p, t.h.data(), t.h.size(), &rep) != N60_XOVER_OK) return false;
    t.b = t.h;
    return true;
}

static std::complex<double> dtft(const std::vector<float> &h, double fs, double hz, double centre) {
    std::complex<double> acc(0.0, 0.0);
    const double w = 2.0 * kPi * hz / fs;
    for (size_t n = 0; n < h.size(); ++n) {
        if (h[n] == 0.0f) continue;
        const double a = -w * (static_cast<double>(n) - centre);
        acc += static_cast<double>(h[n]) * std::complex<double>(std::cos(a), std::sin(a));
    }
    return acc;
}

static double db(double m) { return 20.0 * std::log10(std::max(m, 1e-30)); }

static void render(double fs, const n60_xover_spec &spec, const Taps &t, std::vector<float> &main, std::vector<float> &sub,
                   uint32_t &latency) {
    std::vector<float> params = {static_cast<float>(kSplitHz), 0, 2, 3, 120, 0, 0, 0, 0, 0, static_cast<float>(spec.family),
                                 static_cast<float>(spec.order), static_cast<float>(spec.family), static_cast<float>(spec.order)};
    if (t.mode != N60_BASS_PHASE_NONE) {
        params.insert(params.end(), {static_cast<float>(t.mode), static_cast<float>(t.latency), static_cast<float>(t.h.size()),
                                     static_cast<float>(t.b.size())});
        params.insert(params.end(), t.h.begin(), t.h.end());
        params.insert(params.end(), t.b.begin(), t.b.end());
    }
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
    d.inputChannels = d.outputChannels = kLanes;
    d.stages = &st;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    main.clear();
    sub.clear();
    latency = 0;
    if (n60_graph_build(&d, &g) != N60_STATUS_OK) return;
    latency = n60_graph_latency_frames(g);
    const size_t total = static_cast<size_t>(latency) + t.h.size() + static_cast<size_t>(0.5 * fs);
    main.assign(total, 0.0f);
    sub.assign(total, 0.0f);
    std::vector<float> in[kLanes], out[kLanes];
    for (uint32_t c = 0; c < kLanes; ++c) {
        in[c].assign(kBlock, 0.0f);
        out[c].assign(kBlock, 0.0f);
    }
    const uint32_t sizes[] = {kBlock, 1, 37, 300, kBlock, 129};
    size_t pos = 0;
    for (uint32_t k = 0; pos < total; ++k) {
        const uint32_t n = static_cast<uint32_t>(std::min<size_t>(sizes[k % 6], total - pos));
        in[0][0] = pos == 0 ? 1.0f : 0.0f;
        const float *ip[kLanes];
        float *op[kLanes];
        for (uint32_t c = 0; c < kLanes; ++c) {
            ip[c] = in[c].data();
            op[c] = out[c].data();
        }
        n60_graph_process(g, ip, op, n);
        std::copy(out[0].begin(), out[0].begin() + n, main.begin() + static_cast<std::ptrdiff_t>(pos));
        std::copy(out[2].begin(), out[2].begin() + n, sub.begin() + static_cast<std::ptrdiff_t>(pos));
        in[0][0] = 0.0f;
        pos += n;
    }
    n60_graph_retire(g);
}

int main() {
    for (double fs : kRates) {
        const n60_xover_spec spec{sizeof(n60_xover_spec), N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, kSplitHz};
        n60_xover_cascade hp;
        if (n60_xover_design(&spec, 1, fs, &hp) != N60_XOVER_OK) return 1;
        double mode0Gd = 0.0;
        const struct {
            uint32_t mode, weighting;
        } cases[] = {{N60_BASS_PHASE_NONE, 0},
                     {N60_BASS_PHASE_LINEAR, 0},
                     {N60_BASS_PHASE_COMPENSATED, N60_XOVER_PHASE_WEIGHT_FULL},
                     {N60_BASS_PHASE_COMPENSATED, N60_XOVER_PHASE_WEIGHT_ABOVE}};
        for (const auto &c : cases) {
            Taps t;
            bool ok = true;
            if (c.mode == N60_BASS_PHASE_LINEAR) ok = designLinear(fs, spec, t);
            if (c.mode == N60_BASS_PHASE_COMPENSATED) ok = designCompensated(fs, spec, c.weighting, t);
            if (!ok) return 2;
            std::vector<float> main, sub;
            uint32_t latency = 0;
            render(fs, spec, t, main, sub, latency);
            if (main.empty()) return 3;
            std::vector<float> sum(main.size());
            size_t peak = 0;
            for (size_t i = 0; i < sum.size(); ++i) {
                sum[i] = main[i] + sub[i];
                if (std::fabs(sum[i]) > std::fabs(sum[peak])) peak = i;
            }
            double dev = 0.0, gdErr = 0.0, above = 0.0;
            for (double f = 20.0; f <= 0.45 * fs; f *= std::pow(2.0, 1.0 / 24.0)) {
                dev = std::max(dev, std::fabs(db(std::abs(dtft(sum, fs, f, latency)))));
                const double d = f * 1e-4;
                const double gd = -std::arg(dtft(sum, fs, f + d, latency) / dtft(sum, fs, f - d, latency)) / (2.0 * kPi * 2.0 * d);
                gdErr = std::max(gdErr, std::fabs(gd) * 1000.0);
                if (c.weighting == N60_XOVER_PHASE_WEIGHT_ABOVE && f < kSplitHz / std::sqrt(2.0)) {
                    double re = 0.0, im = 0.0;
                    n60_xover_response(&hp, fs, f, &re, &im);
                    const std::complex<double> ref(re, im);
                    if (db(std::abs(ref)) > -60.0) above = std::max(above, std::fabs(std::arg(dtft(main, fs, f, latency) / ref)));
                }
            }
            if (c.mode == N60_BASS_PHASE_NONE) mode0Gd = gdErr;
            std::printf("case %.0f %u %u %u %zu %.4f %.4f %.4f %.4f\n", fs, c.mode, c.weighting, latency, peak, dev, gdErr, above,
                        mode0Gd);
        }
    }
    return 0;
}
