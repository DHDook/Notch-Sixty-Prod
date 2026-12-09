// libn60core shared crossover phase correction (xover ABI v7, E38 S8, design note I4 4). See n60/xover.h for the contract.
//
// Offline design maths: allocates, deterministic (fixed pass counts, fixed summation order, no threads, no randomness),
// never called from an audio callback. Derivation: a Linkwitz-Riley pair sums to an all-pass A = exp(j phi); passing every
// branch through C = exp(-j phi) exp(-j w L) makes the sum a pure delay of L and leaves each branch's magnitude (|C| = 1).
// C is realised as a finite impulse response by the inverse DFT of the target, cut to 2 L + 1 taps, and made all-pass
// again by alternating projections onto unit magnitude and onto the tap support (Gerchberg-Saxton style, the same
// projection the timing-only room correction uses, core/src/correct/synth.cpp).
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdint>
#include <vector>

#include "n60/xover.h"
#include "../measure/offline_fft.hpp"

namespace {

using Cx = std::complex<double>;
using n60::fft::offline::Cplx;

constexpr double kPi = 3.14159265358979323846;
constexpr uint32_t kPasses = 32;                 // projection passes, as the timing-only correction
constexpr double kFadeSeconds = 0.002;           // half-cosine edge of the taps
constexpr uint64_t kMinTransform = 16384;
constexpr double kMarchStep = 1.0036166659754628;  // 2^(1/192): phase unwrapping step in frequency
constexpr double kCheckStep = 1.0145453349375237;  // 2^(1/48): check points
constexpr double kCheckLowHz = 20.0;
constexpr double kDerivative = 1e-4;              // relative frequency step of the group-delay difference

double wrap(double a) { return a - 2.0 * kPi * std::floor((a + kPi) / (2.0 * kPi)); }

uint64_t nextPow2(uint64_t v) {
    uint64_t n = 1;
    while (n < v) n <<= 1;
    return n;
}

struct Sum {
    double fs = 0.0;
    uint32_t count = 0;
    n60_xover_cascade hp[N60_XOVER_PHASE_MAX_BRANCHES], lp[N60_XOVER_PHASE_MAX_BRANCHES];
    bool hasHp[N60_XOVER_PHASE_MAX_BRANCHES] = {}, hasLp[N60_XOVER_PHASE_MAX_BRANCHES] = {};
    double gain[N60_XOVER_PHASE_MAX_BRANCHES] = {};
    double minCorner = 0.0;
    uint32_t weighting = 0;
    double aboveHz = 0.0;
};

Cx cascadeAt(const n60_xover_cascade &c, double fs, double hz) {
    double re = 1.0, im = 0.0;
    n60_xover_response(&c, fs, hz, &re, &im);
    return Cx(re, im);
}

Cx sumAt(const Sum &s, double hz) {
    Cx a(0.0, 0.0);
    for (uint32_t b = 0; b < s.count; ++b) {
        Cx r(s.gain[b], 0.0);
        if (s.hasHp[b]) r *= cascadeAt(s.hp[b], s.fs, hz);
        if (s.hasLp[b]) r *= cascadeAt(s.lp[b], s.fs, hz);
        a += r;
    }
    return a;
}

double weightAt(const Sum &s, double hz) {
    if (s.weighting == N60_XOVER_PHASE_WEIGHT_FULL) return 1.0;
    const double lo = s.aboveHz / std::sqrt(2.0);
    if (hz <= lo) return 0.0;
    if (hz >= s.aboveHz) return 1.0;
    const double t = std::log2(hz / lo) / 0.5;
    return 0.5 - 0.5 * std::cos(kPi * t);
}

// Phase of the sum at ascending positive frequencies, unwrapped continuously from an anchor 6 octaves below the lowest
// corner (where the phase is its principal value), marching in steps of at most 1/192 octave in both directions.
void unwrappedPhase(const Sum &s, const double *hz, size_t count, double *out) {
    const double anchor = s.minCorner / 64.0;
    const double a0 = std::arg(sumAt(s, anchor));
    size_t split = 0;
    while (split < count && hz[split] < anchor) ++split;
    double cur = anchor, phi = a0, prev = a0;
    for (size_t i = split; i < count; ++i) {
        while (cur < hz[i]) {
            const double next = std::min(hz[i], cur * kMarchStep);
            const double a = std::arg(sumAt(s, next));
            phi += wrap(a - prev);
            prev = a;
            cur = next;
        }
        out[i] = phi;
    }
    cur = anchor;
    phi = prev = a0;
    for (size_t i = split; i-- > 0;) {
        while (cur > hz[i]) {
            const double next = std::max(hz[i], cur / kMarchStep);
            const double a = std::arg(sumAt(s, next));
            phi += wrap(a - prev);
            prev = a;
            cur = next;
        }
        out[i] = phi;
    }
}

int buildSum(const n60_xover_phase_params *p, Sum &s) {
    if (p == nullptr || p->struct_size < sizeof(n60_xover_phase_params) || p->branches == nullptr) return N60_XOVER_ERR_ARGUMENT;
    const double fs = p->sample_rate;
    if (!std::isfinite(fs) || fs < 8000.0 || fs > 768000.0) return N60_XOVER_ERR_ARGUMENT;
    if (p->branch_count == 0 || p->branch_count > N60_XOVER_PHASE_MAX_BRANCHES) return N60_XOVER_ERR_ARGUMENT;
    if (p->weighting > N60_XOVER_PHASE_WEIGHT_ABOVE) return N60_XOVER_ERR_ARGUMENT;
    if (p->weighting == N60_XOVER_PHASE_WEIGHT_ABOVE &&
        (!std::isfinite(p->above_hz) || p->above_hz < 20.0 || p->above_hz > 0.45 * fs)) {
        return N60_XOVER_ERR_CORNER;
    }
    if (p->latency_frames > N60_XOVER_PHASE_MAX_LATENCY_FRAMES || p->max_latency_frames > N60_XOVER_PHASE_MAX_LATENCY_FRAMES) {
        return N60_XOVER_ERR_TOO_LONG;
    }
    s.fs = fs;
    s.count = p->branch_count;
    s.weighting = p->weighting;
    s.aboveHz = p->above_hz;
    s.minCorner = 0.45 * fs;
    for (uint32_t b = 0; b < s.count; ++b) {
        const n60_xover_phase_branch &br = p->branches[b];
        if (br.highpass == nullptr && br.lowpass == nullptr) return N60_XOVER_ERR_ARGUMENT;
        if (!std::isfinite(br.gain_db) || br.gain_db < -60.0 || br.gain_db > 24.0 || br.invert > 1) return N60_XOVER_ERR_ARGUMENT;
        s.gain[b] = std::pow(10.0, br.gain_db / 20.0) * (br.invert ? -1.0 : 1.0);
        for (int hpSide = 1; hpSide >= 0; --hpSide) {
            const n60_xover_spec *spec = hpSide ? br.highpass : br.lowpass;
            if (spec == nullptr) continue;
            if (spec->corner_hz > 0.45 * fs) return N60_XOVER_ERR_CORNER;
            const int st = n60_xover_design(spec, hpSide, fs, hpSide ? &s.hp[b] : &s.lp[b]);
            if (st != N60_XOVER_OK) return st;
            (hpSide ? s.hasHp[b] : s.hasLp[b]) = true;
            s.minCorner = std::min(s.minCorner, spec->corner_hz);
        }
    }
    if (s.weighting == N60_XOVER_PHASE_WEIGHT_ABOVE) s.minCorner = std::min(s.minCorner, s.aboveHz);
    return N60_XOVER_OK;
}

// The check frequencies: 1/48 octave from 20 Hz to min(20 kHz, 0.45 fs).
std::vector<double> checkPoints(double fs) {
    std::vector<double> f;
    const double top = std::min(20000.0, 0.45 * fs);
    for (double x = kCheckLowHz; x <= top * (1.0 + 1e-12); x *= kCheckStep) f.push_back(x);
    return f;
}

// The weighted phase part of the target, -w phi, at each point (L excluded).
struct Target {
    std::vector<double> hz, theta;  // per check point: f- , f, f+ (ascending triples)
};

Target targetAtChecks(const Sum &s, const std::vector<double> &pts) {
    Target t;
    t.hz.reserve(pts.size() * 3);
    for (double f : pts) {
        t.hz.push_back(f * (1.0 - kDerivative));
        t.hz.push_back(f);
        t.hz.push_back(f * (1.0 + kDerivative));
    }
    std::vector<double> phi(t.hz.size());
    unwrappedPhase(s, t.hz.data(), t.hz.size(), phi.data());
    t.theta.resize(t.hz.size());
    for (size_t i = 0; i < t.hz.size(); ++i) t.theta[i] = -weightAt(s, t.hz[i]) * phi[i];
    return t;
}

// Largest group delay (frames) the phase part asks to be advanced: max over the check band of -d(-w phi)/dw negated.
double advanceFrames(const Target &t, double fs) {
    double worst = 0.0;
    for (size_t i = 0; i + 2 < t.hz.size(); i += 3) {
        const double dw = 2.0 * kPi * (t.hz[i + 2] - t.hz[i]) / fs;
        const double gd = -(t.theta[i + 2] - t.theta[i]) / dw;  // group delay of exp(j theta), frames (negative: advance)
        worst = std::max(worst, -gd);
    }
    return worst;
}

struct Checks {
    double devDb = 0.0, gdMs = 0.0, phaseRad = 0.0;
};

bool passes(const Checks &c, uint32_t weighting) {
    if (c.devDb > N60_XOVER_PHASE_ALLPASS_LIMIT_DB) return false;
    if (weighting == N60_XOVER_PHASE_WEIGHT_ABOVE) return c.phaseRad <= N60_XOVER_PHASE_ABOVE_PHASE_LIMIT_RAD;
    return c.gdMs <= N60_XOVER_PHASE_GROUP_DELAY_LIMIT_MS;
}

// Direct evaluation of the taps at the check points: magnitude, residual phase against the target and its slope.
Checks checkDirect(const std::vector<double> &taps, uint32_t L, const Target &t, double fs) {
    Checks c;
    std::vector<double> resid(t.hz.size());
    for (size_t i = 0; i < t.hz.size(); ++i) {
        const double w = 2.0 * kPi * t.hz[i] / fs;
        // H(w) = sum h[n] e^{-j w n}; evaluated relative to the centre (n - L) so the phase stays small.
        Cx acc(0.0, 0.0);
        const Cx step(std::cos(w), -std::sin(w));
        Cx rot(std::cos(w * static_cast<double>(L)), std::sin(w * static_cast<double>(L)));  // e^{-j w (0 - L)}
        for (size_t n = 0; n < taps.size(); ++n) {
            acc += taps[n] * rot;
            rot *= step;
            if ((n & 1023u) == 1023u) rot /= std::abs(rot);
        }
        resid[i] = wrap(std::arg(acc) - t.theta[i]);
        if (i % 3 == 1) {
            c.devDb = std::max(c.devDb, std::fabs(20.0 * std::log10(std::max(std::abs(acc), 1e-30))));
            c.phaseRad = std::max(c.phaseRad, std::fabs(resid[i]));
        }
    }
    for (size_t i = 0; i + 2 < t.hz.size(); i += 3) {
        const double dw = 2.0 * kPi * (t.hz[i + 2] - t.hz[i]) / fs;
        const double gdFrames = -wrap(resid[i + 2] - resid[i]) / dw;
        c.gdMs = std::max(c.gdMs, std::fabs(gdFrames) * 1000.0 / fs);
    }
    return c;
}

// The phase of the sum at the transform's bins 1..N/2 (bin 0 copies bin 1), cached per transform size.
struct BinPhase {
    uint64_t size = 0;
    std::vector<double> theta;  // -w phi per bin
};

void binPhase(const Sum &s, uint64_t size, BinPhase &bp) {
    if (bp.size == size) return;
    const uint64_t half = size / 2;
    std::vector<double> hz(half), phi(half);
    for (uint64_t k = 1; k <= half; ++k) hz[k - 1] = static_cast<double>(k) * s.fs / static_cast<double>(size);
    unwrappedPhase(s, hz.data(), hz.size(), phi.data());
    bp.theta.assign(half + 1, 0.0);
    for (uint64_t k = 1; k <= half; ++k) bp.theta[k] = -weightAt(s, hz[k - 1]) * phi[k - 1];
    bp.theta[0] = bp.theta[1];
    bp.size = size;
}

bool synthesise(const Sum &s, uint32_t L, BinPhase &bp, std::vector<double> &out) {
    const uint64_t taps = 2ull * L + 1;
    const uint64_t size = nextPow2(std::max<uint64_t>(kMinTransform, 4 * taps));
    if (size > n60::fft::offline::kMaxSize) return false;
    binPhase(s, size, bp);
    const uint64_t half = size / 2;
    std::vector<Cplx> target(half + 1);
    for (uint64_t k = 0; k <= half; ++k) {
        const double a = bp.theta[k] - 2.0 * kPi * static_cast<double>(k) * static_cast<double>(L) / static_cast<double>(size);
        if (k == 0 || k == half) {
            target[k] = Cplx{std::cos(a) >= 0.0 ? 1.0 : -1.0, 0.0};  // the DC and Nyquist bins of real taps are real
        } else {
            target[k] = Cplx{std::cos(a), std::sin(a)};
        }
    }
    std::vector<double> impulse;
    if (!n60::fft::offline::realInverse(target, size, impulse)) return false;
    const uint64_t fade = std::min<uint64_t>(L, static_cast<uint64_t>(std::llround(kFadeSeconds * s.fs)));
    out.assign(taps, 0.0);
    const auto shape = [&]() {
        for (uint64_t n = 0; n < taps; ++n) {
            double v = impulse[n];
            const uint64_t edge = std::min(n, taps - 1 - n);
            if (edge < fade) v *= 0.5 * (1.0 - std::cos(kPi * static_cast<double>(edge) / static_cast<double>(fade)));
            out[n] = v;
        }
    };
    shape();
    std::vector<double> padded(size, 0.0);
    std::vector<Cplx> bins;
    for (uint32_t pass = 0; pass < kPasses; ++pass) {
        std::fill(padded.begin(), padded.end(), 0.0);
        std::copy(out.begin(), out.end(), padded.begin());
        if (!n60::fft::offline::realForward(padded.data(), size, bins)) return false;
        for (uint64_t k = 0; k <= half; ++k) {
            const double m = std::hypot(bins[k].re, bins[k].im);
            bins[k] = m > 1e-9 ? Cplx{bins[k].re / m, bins[k].im / m} : target[k];
        }
        if (!n60::fft::offline::realInverse(bins, size, impulse)) return false;
        shape();
    }
    for (double v : out) {
        if (!std::isfinite(v)) return false;
    }
    return true;
}

int design(const n60_xover_phase_params *params, std::vector<double> &taps, n60_xover_phase_report *report) {
    Sum s;
    const int st = buildSum(params, s);
    if (st != N60_XOVER_OK) return st;
    const std::vector<double> pts = checkPoints(s.fs);
    const Target t = targetAtChecks(s, pts);
    BinPhase bp;
    Checks c;
    uint32_t L = params->latency_frames;
    int status = N60_XOVER_OK;
    if (L == 0) {
        const uint32_t budget = params->max_latency_frames != 0 ? params->max_latency_frames : N60_XOVER_PHASE_MAX_LATENCY_FRAMES;
        const double msFrames = s.fs / 1000.0;
        const double start = std::max(1.0, std::ceil(advanceFrames(t, s.fs) / msFrames));
        const double lastMs = std::floor(static_cast<double>(budget) / msFrames);
        // Whole milliseconds from the advance the phase asks for: probe start, start + 1, + 2, + 4 ... (the budget's last whole
        // millisecond at most), then bisect between the last failing and the first passing probe. The checks improve with L,
        // so this finds the shortest passing L in O(log) syntheses; a non-monotone corner can only make L longer, never fail.
        bool found = false;
        double failMs = start - 1.0, passMs = 0.0;
        std::vector<double> passTaps;
        Checks passChecks;
        const auto attempt = [&](double ms, bool &ok) -> bool {
            const uint32_t cand = static_cast<uint32_t>(std::round(ms * msFrames));
            if (!synthesise(s, cand, bp, taps)) return false;
            const Checks cc = checkDirect(taps, cand, t, s.fs);
            ok = passes(cc, s.weighting);
            if (ok) {
                passTaps = taps;
                passChecks = cc;
            }
            return true;
        };
        for (double step = 0.0; start + step <= lastMs;) {
            const double ms = start + step;
            bool ok = false;
            if (!attempt(ms, ok)) return N60_XOVER_ERR_SYNTH;
            if (ok) {
                found = true;
                passMs = ms;
                break;
            }
            failMs = ms;
            const double next = step == 0.0 ? 1.0 : 2.0 * step;
            if (start + step < lastMs && start + next > lastMs) {
                step = lastMs - start;
            } else {
                step = next;
            }
        }
        if (found) {
            while (passMs - failMs > 1.0) {
                const double mid = std::floor(0.5 * (passMs + failMs));
                bool ok = false;
                if (!attempt(mid, ok)) return N60_XOVER_ERR_SYNTH;
                if (ok) {
                    passMs = mid;
                } else {
                    failMs = mid;
                }
            }
            taps.swap(passTaps);
            c = passChecks;
            L = static_cast<uint32_t>(std::round(passMs * msFrames));
        }
        if (!found) {
            L = budget;
            status = N60_XOVER_ERR_PHASE_BUDGET;
            if (L == 0 || !synthesise(s, L, bp, taps)) return N60_XOVER_ERR_PHASE_BUDGET;
            c = checkDirect(taps, L, t, s.fs);
        }
    } else {
        if (!synthesise(s, L, bp, taps)) return N60_XOVER_ERR_SYNTH;
        c = checkDirect(taps, L, t, s.fs);
    }
    if (report != nullptr) {
        report->latency_frames = L;
        report->tap_count = 2 * L + 1;
        report->allpass_deviation_db = c.devDb;
        report->group_delay_error_ms = c.gdMs;
        report->phase_error_rad = c.phaseRad;
    }
    return status;
}

}  // namespace

extern "C" {

int n60_xover_phase_comp_plan(const n60_xover_phase_params *params, n60_xover_phase_report *report) {
    std::vector<double> taps;
    return design(params, taps, report);
}

int n60_xover_phase_comp_synthesize(const n60_xover_phase_params *params, float *taps, uint64_t capacity,
                                    n60_xover_phase_report *report) {
    if (taps == nullptr) return N60_XOVER_ERR_ARGUMENT;
    std::vector<double> out;
    n60_xover_phase_report local{};
    const int st = design(params, out, &local);
    if (st != N60_XOVER_OK && st != N60_XOVER_ERR_PHASE_BUDGET) return st;
    if (capacity < out.size()) return N60_XOVER_ERR_SYNTH;
    for (size_t n = 0; n < out.size(); ++n) taps[n] = static_cast<float>(out[n]);
    if (report != nullptr) *report = local;
    return st;
}

}  // extern "C"
