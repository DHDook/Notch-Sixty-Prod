// E9 S6: per-output headroom maths (n60/headroom.h). Offline; control or worker thread only.
#include "n60/headroom.h"
#include "n60/mimo.h"
#include "n60/xover.h"

#include <algorithm>
#include <cmath>
#include <complex>
#include <cstring>
#include <numeric>
#include <vector>

#include "snapshot.hpp"

namespace {

using Cx = std::complex<double>;
constexpr double kPi = 3.14159265358979323846;

struct Biquad {
    double b0, b1, b2, a1, a2;
};

// One prepared stage: either a cascade of biquads, a pure complex factor source (delay, gain, make-up) or a FIR.
struct Prepared {
    enum Kind { Cascade, Gain, Delay, Fir } kind = Cascade;
    std::vector<Biquad> sections;
    double gain = 1.0;       // Gain: signed linear; Cascade: extra scalar
    double delayFrames = 0;
    const float *taps = nullptr;
    uint32_t tapCount = 0;
    std::vector<double> centres;  // Hz: where a section of this stage peaks, for the scan (E38 S45, G173)
};

Cx biquadAt(const Biquad &q, double w) {
    const Cx z1 = std::polar(1.0, -w);
    const Cx z2 = z1 * z1;
    return (q.b0 + q.b1 * z1 + q.b2 * z2) / (1.0 + q.a1 * z1 + q.a2 * z2);
}

bool addPeq(std::vector<Biquad> &out, uint32_t type, double rate, double hz, double db, double q) {
    double c[5];
    if (!n60::designEqSection(type, rate, hz, db, q, c)) return false;
    out.push_back({c[0], c[1], c[2], c[3], c[4]});
    return true;
}

// The frequency (Hz) of a section's pole pair: 1 - cos w0 = (1 + a1 + a2) / (1 + a2), exact for a bilinear design. Real poles
// or a first-order section have none.
void addPoleCentre(std::vector<double> &out, const Biquad &q, double rate) {
    const double half = 0.5 * (1.0 + q.a1 + q.a2) / (1.0 + q.a2);
    if (half > 0.0 && half < 1.0) out.push_back(std::asin(std::sqrt(half)) * rate / kPi);
}

bool allFinite(const float *p, uint32_t n) {
    for (uint32_t i = 0; i < n; ++i) {
        if (!std::isfinite(p[i])) return false;
    }
    return true;
}

bool prepare(const n60_headroom_stage &s, double rate, Prepared &out) {
    if (s.param_count > N60_HEADROOM_MAX_PARAMS || (s.param_count != 0 && s.params == nullptr)) return false;
    if (s.param_count != 0 && !allFinite(s.params, s.param_count)) return false;
    const float *p = s.params;
    switch (s.kind) {
        case N60_HEADROOM_STAGE_GAIN:
            if (s.param_count != 1) return false;
            out.kind = Prepared::Gain;
            out.gain = p[0];
            return true;
        case N60_HEADROOM_STAGE_DELAY:
            if (s.param_count != 1 || p[0] < 0.0f) return false;
            out.kind = Prepared::Delay;
            out.delayFrames = p[0];
            return true;
        case N60_HEADROOM_STAGE_PEQ:
            if (s.param_count < 4 || s.param_count % 4 != 0) return false;
            for (uint32_t i = 0; i < s.param_count; i += 4) {
                const bool known = (p[i] >= 0.0f && p[i] <= 8.0f) || (p[i] >= 11.0f && p[i] <= 14.0f) || (p[i] >= 16.0f && p[i] <= 24.0f);
                if (!known || p[i] != std::floor(p[i])) return false;
                if (!addPeq(out.sections, static_cast<uint32_t>(p[i]), rate, p[i + 1], p[i + 2], p[i + 3])) return false;
                out.centres.push_back(p[i + 1]);
            }
            return true;
        case N60_HEADROOM_STAGE_BIQUAD:
            if (s.param_count < 5 || s.param_count % 5 != 0) return false;
            for (uint32_t i = 0; i < s.param_count; i += 5) {
                out.sections.push_back({p[i], p[i + 1], p[i + 2], p[i + 3], p[i + 4]});
                addPoleCentre(out.centres, out.sections.back(), rate);
            }
            return true;
        case N60_HEADROOM_STAGE_DEVIATION: {
            // Rebuilt in double, so a corner of a few Hz at 384 kHz keeps the response the graph renders.
            if (s.param_count != 5) return false;
            const double n0 = p[0], n1 = p[1], n2 = p[2], d0 = p[3], d1 = p[4];
            out.sections.push_back({n0 + n1 + n2, -n1 - 2.0 * n2, n2, d1 + 2.0 * d0 - 2.0, 1.0 - d0 - d1});
            addPoleCentre(out.centres, out.sections.back(), rate);
            return true;
        }
        case N60_HEADROOM_STAGE_LINKWITZ: {
            // Designed in double exactly as the graph's XOVER stage does: float biquad coefficients lose the low-frequency
            // response of a 20 Hz transform at 352.8 and 384 kHz.
            if (s.param_count != 4) return false;
            n60_xover_cascade c;
            if (n60_xover_linkwitz(p[0], p[1], p[2], p[3], rate, &c) != N60_XOVER_OK || c.count != 1) return false;
            out.sections.push_back({c.sections[0].b0, c.sections[0].b1, c.sections[0].b2, c.sections[0].a1, c.sections[0].a2});
            addPoleCentre(out.centres, out.sections.back(), rate);
            return true;
        }
        case N60_HEADROOM_STAGE_FIR:
            if (s.tap_count < 1 || s.tap_count > N60_HEADROOM_MAX_FIR_TAPS || s.taps == nullptr) return false;
            if (!allFinite(s.taps, s.tap_count)) return false;
            out.kind = Prepared::Fir;
            out.taps = s.taps;
            out.tapCount = s.tap_count;
            return true;
        case N60_HEADROOM_STAGE_DYN_EQ: {
            if (s.param_count < 16 || (s.param_count - 1) % 15 != 0) return false;
            for (uint32_t i = 1; i + 15 <= s.param_count; i += 15) {
                const float *b = p + i;
                const double shape = b[0], hz = b[1], q = b[2];
                // Largest level the band can reach: static gain plus the full boost when it may boost.
                const double boost = (b[9] == 1.0f || b[9] == 2.0f) ? b[12] : 0.0;
                const double g = std::clamp(static_cast<double>(b[3]) + boost, -42.0, 18.0);
                out.centres.push_back(hz);
                if (shape == 5.0) {
                    if (!addPeq(out.sections, 1, rate, hz, -0.5 * g, q) || !addPeq(out.sections, 2, rate, hz, 0.5 * g, q)) return false;
                    continue;
                }
                static const uint32_t kType[5] = {0, 1, 2, 5, 7};
                if (shape < 0.0 || shape > 4.0) return false;
                if (!addPeq(out.sections, kType[static_cast<int>(shape)], rate, hz, g, q)) return false;
            }
            return true;
        }
        case N60_HEADROOM_STAGE_COMPRESSOR:
            if (s.param_count < 6) return false;
            out.kind = Prepared::Gain;  // below threshold the gain is the make-up
            out.gain = std::pow(10.0, p[5] / 20.0);
            return true;
        default:
            return false;
    }
}

Cx firAt(const float *h, uint32_t n, double w) {
    // Direct DFT by rotation, re-seeded every block so the recurrence error stays far below 1e-9.
    constexpr uint32_t kBlock = 256;
    const Cx step = std::polar(1.0, -w);
    Cx sum = 0.0;
    for (uint32_t base = 0; base < n; base += kBlock) {
        Cx rot = std::polar(1.0, -w * static_cast<double>(base));
        const uint32_t end = std::min(n, base + kBlock);
        for (uint32_t i = base; i < end; ++i) {
            sum += static_cast<double>(h[i]) * rot;
            rot *= step;
        }
    }
    return sum;
}

Cx chainAt(const std::vector<Prepared> &chain, double w) {
    Cx r = 1.0;
    for (const Prepared &s : chain) {
        switch (s.kind) {
            case Prepared::Gain: r *= s.gain; break;
            case Prepared::Delay: r *= std::polar(1.0, -w * s.delayFrames); break;
            case Prepared::Fir: r *= firAt(s.taps, s.tapCount, w); break;
            case Prepared::Cascade:
                for (const Biquad &q : s.sections) r *= biquadAt(q, w);
                break;
        }
    }
    return r;
}

bool prepareChain(const n60_headroom_stage *stages, uint32_t count, double rate, std::vector<Prepared> &out) {
    if (count > 64 || (count != 0 && stages == nullptr)) return false;
    out.resize(count);
    for (uint32_t i = 0; i < count; ++i) {
        if (!prepare(stages[i], rate, out[i])) return false;
    }
    return true;
}

void gatherCentres(const std::vector<Prepared> &chain, std::vector<double> &out) {
    for (const Prepared &s : chain) out.insert(out.end(), s.centres.begin(), s.centres.end());
}

// The frequencies a peak is looked for at: the 1/48-octave grid plus every band centre (E38 S45, G173), ascending. A centre
// counts up to half the sample rate, because the Equalizer places bands above the grid's end at 44.1 kHz.
std::vector<double> scanPoints(double rate, const std::vector<double> &centres) {
    std::vector<double> hz;
    const double maxHz = N60_HEADROOM_MAX_FRACTION * rate;
    for (uint32_t k = 0;; ++k) {
        const double f = N60_HEADROOM_MIN_HZ * std::exp2(static_cast<double>(k) / N60_HEADROOM_GRID_STEPS_PER_OCTAVE);
        if (f > maxHz) break;
        hz.push_back(f);
    }
    for (const double f : centres) {
        if (f >= N60_HEADROOM_MIN_HZ && f < N60_HEADROOM_TOP_FRACTION * rate) hz.push_back(f);
    }
    if (N60_HEADROOM_TOP_FRACTION * rate > N60_HEADROOM_MIN_HZ) hz.push_back(N60_HEADROOM_TOP_FRACTION * rate);  // a high shelf still rises above the last grid point
    std::sort(hz.begin(), hz.end());
    hz.erase(std::unique(hz.begin(), hz.end(), [](double a, double b) { return b - a <= 1.0e-7 * a; }), hz.end());
    return hz;
}

constexpr double kTie = 1.0 + 1.0e-12;  // a later frequency has to be higher by more than rounding to become the peak

// Closes in on the highest local maxima of `value` (linear, one entry per point): overlapping bands peak between their
// centres, and a FIR has no centre to add. At most 4 maxima within 3 dB of the highest, 12 golden-section steps each, so a long
// FIR costs at most 56 more evaluations. `at(hz)` returns the value and keeps the caller's own maxima.
template <class At>
void refinePeaks(const std::vector<double> &hz, const std::vector<double> &value, At at) {
    struct Peak {
        double value;
        size_t index;
    };
    std::vector<Peak> peaks;
    const double top = value.empty() ? 0.0 : *std::max_element(value.begin(), value.end());
    for (size_t i = 0; i < value.size(); ++i) {
        const double left = i > 0 ? value[i - 1] : 0.0, right = i + 1 < value.size() ? value[i + 1] : 0.0;
        if (value[i] <= 0.0 || value[i] < 0.7071 * top || value[i] < left || value[i] < right) continue;
        const bool inside = (i > 0 && value[i] > left * (1.0 + 1.0e-9)) || (i + 1 < value.size() && value[i] > right * (1.0 + 1.0e-9));
        if (inside) peaks.push_back({value[i], i});
    }
    std::stable_sort(peaks.begin(), peaks.end(), [](const Peak &a, const Peak &b) { return a.value > b.value; });
    if (peaks.size() > 4) peaks.resize(4);
    constexpr double kGolden = 0.6180339887498949;
    for (const Peak &p : peaks) {
        double lo = hz[p.index > 0 ? p.index - 1 : 0], hi = hz[std::min(p.index + 1, hz.size() - 1)];
        double a = hi - kGolden * (hi - lo), b = lo + kGolden * (hi - lo);
        double va = at(a), vb = at(b);
        for (int step = 0; step < 12; ++step) {
            if (va >= vb) {
                hi = b; b = a; vb = va;
                a = hi - kGolden * (hi - lo);
                va = at(a);
            } else {
                lo = a; a = b; va = vb;
                b = lo + kGolden * (hi - lo);
                vb = at(b);
            }
        }
    }
}

// One lane's sum of paths and tail, prepared once.
struct Composite {
    std::vector<std::vector<Prepared>> paths;
    std::vector<uint8_t> coherent;
    std::vector<Prepared> tail;

    int build(const n60_headroom_output &o, double rate) {
        if (o.struct_size != sizeof(n60_headroom_output) || o.path_count > 64 || (o.path_count != 0 && o.paths == nullptr)) {
            return N60_HEADROOM_ERR_ARGUMENT;
        }
        paths.resize(o.path_count);
        coherent.resize(o.path_count);
        for (uint32_t i = 0; i < o.path_count; ++i) {
            const n60_headroom_path &p = o.paths[i];
            if (p.combine > N60_HEADROOM_COMBINE_POWER) return N60_HEADROOM_ERR_ARGUMENT;
            if (!prepareChain(p.stages, p.stage_count, rate, paths[i])) return N60_HEADROOM_ERR_STAGE;
            coherent[i] = o.strict != 0 || p.combine == N60_HEADROOM_COMBINE_COHERENT;
        }
        return prepareChain(o.tail_stages, o.tail_stage_count, rate, tail) ? N60_HEADROOM_OK : N60_HEADROOM_ERR_STAGE;
    }

    void centres(std::vector<double> &out) const {
        for (const auto &p : paths) gatherCentres(p, out);
        gatherCentres(tail, out);
    }

    double magnitude(double w) const {
        if (paths.empty()) return 0.0;
        Cx sum = 0.0;
        double power = 0.0;
        for (size_t i = 0; i < paths.size(); ++i) {
            const Cx h = chainAt(paths[i], w);
            if (coherent[i] != 0) sum += h; else power += std::norm(h);
        }
        return std::sqrt(std::norm(sum) + power) * std::abs(chainAt(tail, w));
    }
};

// E12 S28b1: ITU-R BS.1770-4 K-weighting power at `w` (rad/sample), the two biquads designed for any rate by the
// bilinear transform from the standard's analogue prototypes (shelf 1681.97 Hz, +4 dB; high-pass 38.14 Hz).
double kWeightPower(double rate, double w) {
    const auto design = [&](double f0, double gainDb, double q, bool shelf, Biquad &out) {
        const double k = std::tan(kPi * f0 / rate);
        if (shelf) {
            const double vh = std::pow(10.0, gainDb / 20.0), vb = std::pow(vh, 0.4996667741545416);
            const double a0 = 1.0 + k / q + k * k;
            out = {(vh + vb * k / q + k * k) / a0, 2.0 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0,
                   2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0};
        } else {
            const double a0 = 1.0 + k / q + k * k;
            out = {1.0 / a0, -2.0 / a0, 1.0 / a0, 2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0};
        }
    };
    Biquad shelf{}, hp{};
    design(1681.974450955533, 3.999843853973347, 0.7071752369554196, true, shelf);
    design(38.13547087602444, 0.0, 0.5003270373238773, false, hp);
    // The high-pass of BS.1770 has unnormalised numerator [1,-2,1]; `design` divided by a0, so undo that scale.
    const double hpScale = 1.0 + std::tan(kPi * 38.13547087602444 / rate) / 0.5003270373238773 +
                           std::pow(std::tan(kPi * 38.13547087602444 / rate), 2.0);
    return std::norm(biquadAt(shelf, w)) * std::norm(biquadAt(hp, w)) * hpScale * hpScale;
}

}  // namespace

extern "C" {

uint32_t n60_headroom_abi_version(void) { return N60_HEADROOM_ABI_VERSION; }

int n60_headroom_evaluate(const n60_headroom_output *o, n60_headroom_result *r) {
    if (o == nullptr || r == nullptr || o->struct_size != sizeof(n60_headroom_output) ||
        r->struct_size != sizeof(n60_headroom_result) || !std::isfinite(o->sample_rate) || o->sample_rate < 8000.0 ||
        o->sample_rate > 768000.0 || o->path_count < 1 || o->path_count > 64 || o->paths == nullptr ||
        !std::isfinite(o->ceiling_db)) {
        return N60_HEADROOM_ERR_ARGUMENT;
    }
    Composite sum;
    if (const int rc = sum.build(*o, o->sample_rate); rc != N60_HEADROOM_OK) return rc;
    std::vector<double> centres;
    sum.centres(centres);
    const std::vector<double> hz = scanPoints(o->sample_rate, centres);
    double best = 0.0, bestHz = N60_HEADROOM_MIN_HZ;
    const auto at = [&](double f) {
        const double mag = sum.magnitude(2.0 * kPi * f / o->sample_rate);
        if (mag > best * kTie) {
            best = mag;
            bestHz = f;
        }
        return mag;
    };
    std::vector<double> value(hz.size());
    for (size_t i = 0; i < hz.size(); ++i) value[i] = at(hz[i]);
    refinePeaks(hz, value, at);
    const double bestDb = 20.0 * std::log10(std::max(best, 1.0e-30));
    r->peak_gain_db = bestDb;
    r->peak_hz = bestHz;
    r->true_peak_margin_db = N60_HEADROOM_TRUE_PEAK_MARGIN_DB;
    r->required_trim_db = std::max(0.0, bestDb + N60_HEADROOM_TRUE_PEAK_MARGIN_DB - o->ceiling_db);
    r->grid_points = static_cast<uint32_t>(hz.size());
    return N60_HEADROOM_OK;
}

int n60_headroom_weighted_level(const n60_headroom_output *o, n60_headroom_level_result *r) {
    if (o == nullptr || r == nullptr || o->struct_size != sizeof(n60_headroom_output) ||
        r->struct_size != sizeof(n60_headroom_level_result) || !std::isfinite(o->sample_rate) || o->sample_rate < 8000.0 ||
        o->sample_rate > 768000.0 || o->path_count < 1 || o->path_count > 64 || o->paths == nullptr) {
        return N60_HEADROOM_ERR_ARGUMENT;
    }
    std::vector<std::vector<Prepared>> paths(o->path_count);
    std::vector<Prepared> tail;
    for (uint32_t i = 0; i < o->path_count; ++i) {
        const n60_headroom_path &p = o->paths[i];
        if (p.combine > N60_HEADROOM_COMBINE_POWER) return N60_HEADROOM_ERR_ARGUMENT;
        if (!prepareChain(p.stages, p.stage_count, o->sample_rate, paths[i])) return N60_HEADROOM_ERR_STAGE;
    }
    if (!prepareChain(o->tail_stages, o->tail_stage_count, o->sample_rate, tail)) return N60_HEADROOM_ERR_STAGE;

    // Pink noise has equal power per octave, so on a log-spaced grid every point has the same weight.
    const double maxHz = std::min(N60_HEADROOM_MAX_FRACTION * o->sample_rate, N60_HEADROOM_LEVEL_MAX_HZ);
    double sumChain = 0.0, sumFlat = 0.0;
    uint32_t points = 0;
    for (uint32_t k = 0;; ++k) {
        const double hz = N60_HEADROOM_MIN_HZ * std::exp2(static_cast<double>(k) / N60_HEADROOM_GRID_STEPS_PER_OCTAVE);
        if (hz > maxHz) break;
        const double w = 2.0 * kPi * hz / o->sample_rate;
        Cx coherent = 0.0;
        double power = 0.0;
        for (uint32_t i = 0; i < o->path_count; ++i) {
            const Cx h = chainAt(paths[i], w);
            if (o->strict != 0 || o->paths[i].combine == N60_HEADROOM_COMBINE_COHERENT) {
                coherent += h;
            } else {
                power += std::norm(h);
            }
        }
        const double mag2 = (std::norm(coherent) + power) * std::norm(chainAt(tail, w));
        const double kw = kWeightPower(o->sample_rate, w);
        sumChain += mag2 * kw;
        sumFlat += kw;
        ++points;
    }
    if (points == 0 || !(sumFlat > 0.0)) return N60_HEADROOM_ERR_ARGUMENT;
    const double ratio = sumChain / sumFlat;
    r->power_ratio = ratio;
    r->level_db = 10.0 * std::log10(std::max(ratio, 1.0e-30));
    r->grid_points = points;
    return N60_HEADROOM_OK;
}

int n60_headroom_mimo_term(double sample_rate, const float *params, uint32_t param_count, uint32_t source,
                           double *peak_gain_db, double *peak_hz) {
    if (params == nullptr || peak_gain_db == nullptr || !std::isfinite(sample_rate) || sample_rate < 44100.0 ||
        sample_rate > 384000.5 || param_count < 8) {
        return N60_HEADROOM_ERR_ARGUMENT;
    }
    const double dD = params[0], dT = params[1], dS = params[2], dTau = params[3];
    if (!(dD >= 1.0 && dD <= 128.0) || !(dT >= 1.0 && dT <= 4096.0) || !(dS >= 1.0 && dS <= 8.0) || !(dTau >= 0.0) || !std::isfinite(dTau) ||
        dD != std::floor(dD) || dT != std::floor(dT) || dS != std::floor(dS)) {
        return N60_HEADROOM_ERR_ARGUMENT;
    }
    const uint32_t D = static_cast<uint32_t>(dD), T = static_cast<uint32_t>(dT), S = static_cast<uint32_t>(dS);
    if (source >= S || param_count != 8u + S + S * S * T) return N60_HEADROOM_ERR_ARGUMENT;
    const double fsLow = sample_rate / D, tauSeconds = dTau / sample_rate;
    const float *taps = params + 8 + S;
    const double maxHz = std::min(0.4 * fsLow, 1000.0);
    double best = 1.0, bestHz = 0.0;  // the direct path alone is 0 dB
    for (double hz = 5.0; hz <= maxHz; hz += 0.25) {
        const double wLow = 2.0 * kPi * hz / fsLow;
        double gain = 0.0;
        for (uint32_t t = 0; t < S; ++t) {
            Cx e = firAt(taps + (static_cast<size_t>(source) * S + t) * T, T, wLow);
            if (t == source) e += std::polar(1.0, -2.0 * kPi * hz * tauSeconds);
            gain += std::abs(e);
        }
        if (gain > best) {
            best = gain;
            bestHz = hz;
        }
    }
    *peak_gain_db = 20.0 * std::log10(best);
    if (peak_hz != nullptr) *peak_hz = bestHz;
    return N60_HEADROOM_OK;
}

double n60_headroom_mimo_budget_db(double ceiling_db, double trim_allowance_db, double chain_peak_db) {
    return ceiling_db - N60_HEADROOM_TRUE_PEAK_MARGIN_DB - chain_peak_db + trim_allowance_db;
}

// ---- Signals added after the volume and balance (v6, E38 S41, G166) ----

namespace {

constexpr double kSilentGain = 1.0e-10;  // -200 dB

double gainDb(double linear) { return 20.0 * std::log10(std::max(linear, kSilentGain)); }

bool dominated(const double *row, const double *by, uint32_t width) {
    for (uint32_t i = 0; i < width; ++i) {
        if (row[i] > by[i]) return false;
    }
    return true;
}

}  // namespace

int n60_headroom_mimo_weights(double sample_rate, const float *params, uint32_t param_count, uint32_t source,
                              double *weights, uint32_t capacity_values, uint32_t *out_rows, double *out_max_hz) {
    if (params == nullptr || weights == nullptr || out_rows == nullptr || out_max_hz == nullptr || !std::isfinite(sample_rate) ||
        sample_rate < 44100.0 || sample_rate > 384000.5 || param_count < 8 || !allFinite(params, param_count)) {
        return N60_HEADROOM_ERR_ARGUMENT;
    }
    const double dD = params[0], dT = params[1], dS = params[2], dTau = params[3];
    if (!(dD >= 1.0 && dD <= 128.0) || !(dT >= 1.0 && dT <= N60_MIMO_MAX_TAPS) || !(dS >= 1.0 && dS <= N60_MIMO_MAX_SOURCES) ||
        !(dTau >= 0.0) || dD != std::floor(dD) || dT != std::floor(dT) || dS != std::floor(dS)) {
        return N60_HEADROOM_ERR_ARGUMENT;
    }
    const uint32_t D = static_cast<uint32_t>(dD), T = static_cast<uint32_t>(dT), S = static_cast<uint32_t>(dS), width = S + 1;
    if (source >= S || param_count != 8u + S + S * S * T || capacity_values < N60_HEADROOM_MIMO_MAX_ROWS * width) {
        return N60_HEADROOM_ERR_ARGUMENT;
    }
    const double fsLow = sample_rate / D, tauSeconds = dTau / sample_rate;
    const float *taps = params + 8 + S;
    const double maxHz = std::min(0.4 * fsLow, 1000.0);
    std::vector<double> all;
    std::vector<double> total;
    for (double hz = 5.0; hz <= maxHz; hz += 0.25) {
        const double wLow = 2.0 * kPi * hz / fsLow;
        const size_t at = all.size();
        all.resize(at + width);
        double sum = 0.0;
        for (uint32_t t = 0; t < S; ++t) {
            const Cx e = firAt(taps + (static_cast<size_t>(source) * S + t) * T, T, wLow);
            all[at + 1 + t] = std::abs(e);
            sum += all[at + 1 + t];
            if (t == source) all[at] = std::abs(e + std::polar(1.0, -2.0 * kPi * hz * tauSeconds));
        }
        total.push_back(sum + all[at]);
    }
    // Largest rows first, so a row is only ever covered by one that is already kept. The comparison stops after 256 kept rows:
    // keeping too many is harmless.
    std::vector<uint32_t> order(total.size());
    std::iota(order.begin(), order.end(), 0u);
    std::stable_sort(order.begin(), order.end(), [&](uint32_t a, uint32_t b) { return total[a] > total[b]; });
    std::fill(weights, weights + width, 0.0);
    weights[0] = 1.0;
    uint32_t rows = 1;
    for (const uint32_t index : order) {
        const double *row = all.data() + static_cast<size_t>(index) * width;
        bool covered = false;
        for (uint32_t k = 0; k < std::min(rows, 256u) && !covered; ++k) covered = dominated(row, weights + static_cast<size_t>(k) * width, width);
        if (covered) continue;
        std::memcpy(weights + static_cast<size_t>(rows) * width, row, width * sizeof(double));
        ++rows;
    }
    // The treatment still plays between `maxHz` and half the low rate (E38 S42, G168). One row holds the largest weight of each
    // column there, so a filter that rises above 1,000 Hz is never read too low; with no row left it is merged into the last.
    std::vector<double> top(width, 0.0);
    for (double hz = maxHz; hz <= 0.5 * fsLow; hz += 0.25) {
        const double wLow = 2.0 * kPi * hz / fsLow;
        for (uint32_t t = 0; t < S; ++t) {
            const Cx e = firAt(taps + (static_cast<size_t>(source) * S + t) * T, T, wLow);
            top[1 + t] = std::max(top[1 + t], std::abs(e));
            if (t == source) top[0] = std::max(top[0], std::abs(e + std::polar(1.0, -2.0 * kPi * hz * tauSeconds)));
        }
    }
    bool covered = false;
    for (uint32_t k = 0; k < rows && !covered; ++k) covered = dominated(top.data(), weights + static_cast<size_t>(k) * width, width);
    if (!covered) {
        if (rows < N60_HEADROOM_MIMO_MAX_ROWS) {
            std::memcpy(weights + static_cast<size_t>(rows) * width, top.data(), width * sizeof(double));
            ++rows;
        } else {
            double *last = weights + static_cast<size_t>(rows - 1) * width;
            for (uint32_t i = 0; i < width; ++i) last[i] = std::max(last[i], top[i]);
        }
    }
    *out_rows = rows;
    *out_max_hz = 0.5 * fsLow;
    return N60_HEADROOM_OK;
}

int n60_headroom_evaluate_injected(double sample_rate, const n60_headroom_output *programme,
                                   const n60_headroom_injection *x, double trim_db, double ceiling_db,
                                   n60_headroom_injected_result *r) {
    if (x == nullptr || r == nullptr || x->struct_size != sizeof(n60_headroom_injection) ||
        r->struct_size != sizeof(n60_headroom_injected_result) || !std::isfinite(sample_rate) || sample_rate < 8000.0 ||
        sample_rate > 768000.0 || !std::isfinite(trim_db) || !std::isfinite(ceiling_db) || !std::isfinite(x->level) ||
        x->level < 0.0 || x->feed_count > N60_MIMO_MAX_SOURCES || x->own_feed < -1 ||
        x->own_feed >= static_cast<int32_t>(x->feed_count) ||
        (x->own_feed >= 0 && (programme == nullptr || programme->path_count == 0))) {
        return N60_HEADROOM_ERR_ARGUMENT;
    }
    const uint32_t S = x->feed_count, width = S + 1;
    if (S != 0) {
        if (x->feeds == nullptr || x->weights == nullptr || x->weight_rows < 1 || x->weight_rows > N60_HEADROOM_MIMO_MAX_ROWS ||
            !std::isfinite(x->feed_max_hz)) {
            return N60_HEADROOM_ERR_ARGUMENT;
        }
        for (size_t i = 0; i < static_cast<size_t>(x->weight_rows) * width; ++i) {
            if (!std::isfinite(x->weights[i]) || x->weights[i] < 0.0) return N60_HEADROOM_ERR_ARGUMENT;
        }
    }
    Composite own;
    if (programme != nullptr) {
        if (const int rc = own.build(*programme, sample_rate); rc != N60_HEADROOM_OK) return rc;
    }
    std::vector<Composite> feeds(S);
    for (uint32_t t = 0; t < S; ++t) {
        if (static_cast<int32_t>(t) == x->own_feed) continue;  // counted by the programme's own weight
        if (const int rc = feeds[t].build(x->feeds[t], sample_rate); rc != N60_HEADROOM_OK) return rc;
    }
    std::vector<Prepared> after;
    if (!prepareChain(x->after_stages, x->after_stage_count, sample_rate, after)) return N60_HEADROOM_ERR_STAGE;

    const double untrim = std::pow(10.0, -trim_db / 20.0), ceiling = std::pow(10.0, (ceiling_db - N60_HEADROOM_TRUE_PEAK_MARGIN_DB) / 20.0);
    std::vector<double> centres;
    own.centres(centres);
    for (const Composite &f : feeds) f.centres(centres);
    gatherCentres(after, centres);
    const std::vector<double> scan = scanPoints(sample_rate, centres);
    double peak = 0.0, peakHz = 0.0, peakR = 0.0, peakI = 0.0, ratio = 0.0, trimmed = 0.0;
    std::vector<double> feed(S, 0.0);
    struct Point {
        double sum, need;
    };
    const auto at = [&](double hz) {
        const double w = 2.0 * kPi * hz / sample_rate;
        const double p = own.magnitude(w), a = std::abs(chainAt(after, w));
        double follows = p;
        if (S != 0 && (!own.paths.empty() || hz <= x->feed_max_hz)) {
            for (uint32_t t = 0; t < S; ++t) feed[t] = static_cast<int32_t>(t) == x->own_feed ? 0.0 : feeds[t].magnitude(w) * a;
            for (uint32_t row = 0; row < x->weight_rows; ++row) {
                const double *c = x->weights + static_cast<size_t>(row) * width;
                double sum = x->own_feed >= 0 ? p * c[0] : p;
                for (uint32_t t = 0; t < S; ++t) sum += feed[t] * c[1 + t];
                follows = std::max(follows, sum);
            }
        }
        const double R = follows * untrim, I = a * x->level;
        if (R + I > peak * kTie) {
            peak = R + I;
            peakHz = hz;
        }
        peakR = std::max(peakR, R);
        peakI = std::max(peakI, I);
        trimmed = std::max(trimmed, follows + I);
        const double need = I < ceiling ? R / (ceiling - I) : 0.0;
        ratio = std::max(ratio, need);
        return Point{R + I, need};
    };
    std::vector<double> value(scan.size()), need(scan.size());
    for (size_t i = 0; i < scan.size(); ++i) {
        const Point v = at(scan[i]);
        value[i] = v.sum;
        need[i] = v.need;
    }
    refinePeaks(scan, value, [&](double hz) { return at(hz).sum; });
    // With an independent source the trim is set where R / (C - I) is highest, which need not be the peak of the sum.
    if (x->level > 0.0) refinePeaks(scan, need, [&](double hz) { return at(hz).need; });
    const bool fits = peakI <= N60_HEADROOM_INJECTION_MAX_SHARE * ceiling;
    const double untrimmedNeed = fits ? ratio : peakR / ceiling;
    r->peak_gain_db = gainDb(peak);
    r->peak_hz = peakHz;
    r->programme_peak_db = gainDb(peakR);
    r->injected_peak_db = gainDb(peakI);
    r->required_trim_db = std::max(0.0, gainDb(untrimmedNeed));
    r->trim_fits = fits ? 1 : 0;
    r->over_at_trim = gainDb(trimmed) > gainDb(ceiling) + 0.05 ? 1 : 0;
    r->grid_points = static_cast<uint32_t>(scan.size());
    return N60_HEADROOM_OK;
}

// ---- Shell helpers of the output headroom model (v5, E21 S15 part 3n, G119): literal ports of the Swift ----

namespace {

// Modified Bessel function of the first kind, order 0, by its power series sum (x/2)^(2k) / (k!)^2, stopped when a
// term falls below 1e-12 of the sum.
double besselI0(double x) {
    double sum = 1.0, term = 1.0, k = 1.0;
    while (term > 1e-12 * sum) {
        const double h = x / (2.0 * k);
        term *= h * h;
        sum += term;
        k += 1.0;
    }
    return sum;
}

// Swift Int(Float) for the stage header: truncation toward zero (the caller checked finiteness).
int64_t truncInt(float v) {
    const double d = static_cast<double>(v);
    if (d >= 9.0e18) return INT64_MAX;
    if (d <= -9.0e18) return INT64_MIN;
    return static_cast<int64_t>(std::trunc(d));
}

}  // namespace

int n60_headroom_two_band_taps(const float *p, uint32_t count, float *out, uint32_t capacity, uint32_t *out_count) {
    if (p == nullptr) return N60_HEADROOM_ERR_ARGUMENT;
    if (count < 3 || !std::isfinite(p[0]) || !std::isfinite(p[1]) || !std::isfinite(p[2])) return N60_HEADROOM_ERR_STAGE;
    const int64_t d = truncInt(p[0]), n = truncInt(p[1]), m = truncInt(p[2]);
    if (!(d == 1 || d == 2 || d == 4 || d == 8 || d == 16 || d == 32) || n < 1 || m < 1) return N60_HEADROOM_ERR_STAGE;
    if (n > static_cast<int64_t>(count) || m > static_cast<int64_t>(count)) return N60_HEADROOM_ERR_STAGE;
    int64_t header;
    if (static_cast<int64_t>(count) == 4 + n + m) header = 4;
    else if (static_cast<int64_t>(count) == 3 + n + m) header = 3;
    else return N60_HEADROOM_ERR_STAGE;
    int64_t e = 0;
    if (header == 4) {
        if (!std::isfinite(p[3])) return N60_HEADROOM_ERR_STAGE;
        e = truncInt(p[3]);
    }
    if (e < 0 || e > static_cast<int64_t>(N60_HEADROOM_MAX_FIR_TAPS)) return N60_HEADROOM_ERR_STAGE;
    const int64_t h = d == 1 ? 0 : 32 * d;
    const int64_t total = std::max(h + e + n, d * (m - 1) + 2 * h + 1);
    if (total > static_cast<int64_t>(N60_HEADROOM_MAX_FIR_TAPS)) return N60_HEADROOM_ERR_STAGE;
    if (out_count != nullptr) *out_count = static_cast<uint32_t>(total);
    if (out == nullptr || out_count == nullptr || capacity < total) return N60_HEADROOM_ERR_ARGUMENT;

    std::vector<double> kernel(static_cast<size_t>(2 * h + 1), 0.0);
    if (d == 1) {
        kernel[0] = 1.0;
    } else {
        const double cutoff = 0.5 / static_cast<double>(d), beta = N60_HEADROOM_TWO_BAND_KAISER_BETA;
        const double norm = besselI0(beta);
        for (int64_t i = 0; i <= 2 * h; ++i) {
            const double t = static_cast<double>(i - h);
            const double sinc = t == 0.0 ? cutoff : std::sin(kPi * cutoff * t) / (kPi * t);
            const double r = static_cast<double>(i - h) / static_cast<double>(h);
            kernel[static_cast<size_t>(i)] = sinc * besselI0(beta * std::sqrt(1.0 - r * r)) / norm;
        }
        double sum = 0.0;
        for (double v : kernel) sum += v;
        for (double &v : kernel) v /= sum;
    }
    std::vector<double> acc(static_cast<size_t>(total), 0.0);
    for (int64_t i = 0; i < n; ++i) acc[static_cast<size_t>(h + e + i)] += static_cast<double>(p[header + i]);
    for (int64_t j = 0; j < m; ++j) {
        const double v = static_cast<double>(p[header + n + j]);
        if (v == 0.0) continue;
        double *dst = acc.data() + d * j;
        for (size_t k = 0; k < kernel.size(); ++k) dst[k] += v * kernel[k];
    }
    for (int64_t i = 0; i < total; ++i) out[i] = static_cast<float>(acc[static_cast<size_t>(i)]);
    return N60_HEADROOM_OK;
}

int n60_headroom_deviation_biquad(const float *dev, float *direct) {
    if (dev == nullptr || direct == nullptr) return N60_HEADROOM_ERR_ARGUMENT;
    const double n0 = dev[0], n1 = dev[1], n2 = dev[2], d0 = dev[3], d1 = dev[4];
    direct[0] = static_cast<float>(n0 + n1 + n2);
    direct[1] = static_cast<float>(-n1 - 2.0 * n2);
    direct[2] = static_cast<float>(n2);
    direct[3] = static_cast<float>(d1 + 2.0 * d0 - 2.0);
    direct[4] = static_cast<float>(1.0 - d0 - d1);
    return N60_HEADROOM_OK;
}

}  // extern "C"
