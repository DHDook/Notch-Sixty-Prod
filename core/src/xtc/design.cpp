// Crosstalk cancellation design core (E35 S1). See n60/xtc.h and the design note in docs/epics/E35.md.
//
// Offline only: allocates, never called from an audio callback. Deterministic: fixed summation order, no threads.
// Regularised 2 x 2 inversion with one constant beta per Kirkeby et al. (IEEE Trans. Speech Audio Process. 1998) and
// Kirkeby and Nelson (J. Audio Eng. Soc. 1999). The closed-form 2 x 2 inverse needs no general linear algebra, so the
// in-house core/src/linalg is not used here (it would add nothing for a 2 x 2 Hermitian solve).
#include "n60/xtc.h"

#include <algorithm>
#include <cmath>
#include <complex>
#include <cstring>
#include <vector>

#include "../measure/offline_fft.hpp"

namespace {

using Cx = std::complex<double>;
using n60::fft::offline::Cplx;

constexpr double kPi = 3.14159265358979323846;
constexpr double kLevelLowHz = 200.0;
constexpr double kLevelHighHz = 8000.0;
constexpr double kOnsetThreshold = 0.1;  // -20 dB below the largest peak of the four responses
constexpr double kOnsetGuardSeconds = 0.001;
constexpr double kRippleDb = 0.35;  // allowance (not a proof) for the row gain between dense-grid bins

bool rateOk(double fs) { return std::isfinite(fs) && fs >= 44100.0 && fs <= 384000.0; }

bool tapsOk(uint32_t n) { return n >= N60_XTC_MIN_TAPS && n <= N60_XTC_MAX_TAPS && (n & (n - 1u)) == 0u; }

uint64_t nextPow2(uint64_t v) {
    uint64_t p = 1;
    while (p < v) p <<= 1u;
    return p;
}

int32_t checkOptions(const n60_xtc_options *o) {
    if (o == nullptr || o->struct_size < sizeof(n60_xtc_options)) return N60_XTC_ERR_ARGUMENT;
    if (!rateOk(o->sample_rate)) return N60_XTC_ERR_RATE;
    if (!tapsOk(o->tap_count)) return N60_XTC_ERR_TAPS;
    if (!std::isfinite(o->regularisation) || o->regularisation < N60_XTC_MIN_REGULARISATION ||
        o->regularisation > N60_XTC_MAX_REGULARISATION) {
        return N60_XTC_ERR_ARGUMENT;
    }
    if (!std::isfinite(o->strength) || o->strength < 0.0 || o->strength > 1.0) return N60_XTC_ERR_ARGUMENT;
    return N60_XTC_OK;
}

// Plant on bins 0 .. n/2 of an n-point grid: h[k * 4 + e * 2 + s] = H[ear e][speaker s].
using Plant = std::vector<Cx>;

uint64_t levelBin(double hz, double fs, uint64_t n) {
    const double b = std::floor(hz * static_cast<double>(n) / fs + 0.5);
    return b < 1.0 ? 1u : static_cast<uint64_t>(b);
}

// One broadband scale so that the mean ipsilateral power over the level band is 1. Returns 0 for a silent plant.
double levelScale(const Plant &h, double fs, uint64_t n) {
    const uint64_t lo = levelBin(kLevelLowHz, fs, n);
    const uint64_t hi = levelBin(std::fmin(kLevelHighHz, 0.45 * fs), fs, n);
    double sum = 0.0;
    uint64_t count = 0;
    for (uint64_t k = lo; k <= hi; ++k) {
        sum += 0.5 * (std::norm(h[k * 4 + 0]) + std::norm(h[k * 4 + 3]));
        ++count;
    }
    const double mean = count > 0 ? sum / static_cast<double>(count) : 0.0;
    if (!(mean > 1e-30) || !std::isfinite(mean)) return 0.0;
    return 1.0 / std::sqrt(mean);
}

// The design shared by both modes: plant on an n-point grid (already level-scaled), constant beta, strength, modelling
// delay taps/2; writes four filters of `taps` taps and fills the realised figures.
int32_t designFromPlant(const n60_xtc_options &o, const Plant &h, uint64_t n, float *out, n60_xtc_info &info) {
    const uint32_t taps = o.tap_count;
    const uint32_t m = taps / 2u;
    const double beta = o.regularisation;
    const double a = o.strength;
    const uint64_t bins = n / 2 + 1;
    std::vector<Cplx> spec[4];
    for (auto &s : spec) s.assign(bins, Cplx{0.0, 0.0});
    for (uint64_t k = 0; k < bins; ++k) {
        const Cx h00 = h[k * 4 + 0], h01 = h[k * 4 + 1], h10 = h[k * 4 + 2], h11 = h[k * 4 + 3];
        // A = H^H H + beta I (Hermitian, positive definite for beta > 0).
        const double a00 = std::norm(h00) + std::norm(h10) + beta;
        const double a11 = std::norm(h01) + std::norm(h11) + beta;
        const Cx a01 = std::conj(h00) * h01 + std::conj(h10) * h11;
        const double det = a00 * a11 - std::norm(a01);
        // inv(A) = [a11, -a01; -conj(a01), a00] / det; C = inv(A) H^H, H^H[s][e] = conj(H[e][s]).
        const Cx hh00 = std::conj(h00), hh01 = std::conj(h10), hh10 = std::conj(h01), hh11 = std::conj(h11);
        Cx c00 = (a11 * hh00 - a01 * hh10) / det;
        Cx c01 = (a11 * hh01 - a01 * hh11) / det;
        Cx c10 = (-std::conj(a01) * hh00 + a00 * hh10) / det;
        Cx c11 = (-std::conj(a01) * hh01 + a00 * hh11) / det;
        c00 = a * c00 + (1.0 - a);
        c01 = a * c01;
        c10 = a * c10;
        c11 = a * c11 + (1.0 - a);
        const double phase = -2.0 * kPi * static_cast<double>(k) * static_cast<double>(m) / static_cast<double>(n);
        const Cx d(std::cos(phase), std::sin(phase));
        const Cx c[4] = {c00 * d, c01 * d, c10 * d, c11 * d};
        for (int f = 0; f < 4; ++f) {
            spec[f][k] = Cplx{c[f].real(), (k == 0 || k == bins - 1) ? 0.0 : c[f].imag()};
        }
    }
    // Cut to taps with a Tukey taper at both ends.
    const uint32_t taper = taps / 16u;
    std::vector<double> x;
    for (int f = 0; f < 4; ++f) {
        if (!n60::fft::offline::realInverse(spec[f], n, x)) return N60_XTC_ERR_ALLOC;
        float *dst = out + static_cast<size_t>(f) * taps;
        for (uint32_t i = 0; i < taps; ++i) {
            double w = 1.0;
            if (i < taper) {
                w = 0.5 - 0.5 * std::cos(kPi * (static_cast<double>(i) + 0.5) / static_cast<double>(taper));
            } else if (i >= taps - taper) {
                const uint32_t j = taps - 1u - i;
                w = 0.5 - 0.5 * std::cos(kPi * (static_cast<double>(j) + 0.5) / static_cast<double>(taper));
            }
            dst[i] = static_cast<float>(x[i] * w);
        }
    }
    // Realised figures on a dense grid of at least 8 x taps points; every r-th bin is a design bin. (A long measured
    // plant already gives a design grid that fine, so r is 1 there.)
    const uint64_t r = n >= 8ull * taps ? 1u : (8ull * taps) / n;
    const uint64_t nd = r * n;
    const uint64_t dbins = nd / 2 + 1;
    std::vector<Cplx> real[4];
    std::vector<double> pad(nd, 0.0);
    for (int f = 0; f < 4; ++f) {
        const float *src = out + static_cast<size_t>(f) * taps;
        for (uint32_t i = 0; i < taps; ++i) pad[i] = static_cast<double>(src[i]);
        for (uint64_t i = taps; i < nd; ++i) pad[i] = 0.0;
        if (!n60::fft::offline::realForward(pad.data(), nd, real[f])) return N60_XTC_ERR_ALLOC;
    }
    const double fs = o.sample_rate;
    const uint64_t lo = levelBin(kLevelLowHz, fs, n);
    const uint64_t hi = levelBin(std::fmin(kLevelHighHz, 0.45 * fs), fs, n);
    double maxGain = 0.0, own = 0.0, other = 0.0;
    for (uint64_t kd = 0; kd < dbins; ++kd) {
        Cx c[4];
        for (int f = 0; f < 4; ++f) c[f] = Cx(real[f][kd].re, real[f][kd].im);
        const double row0 = std::abs(c[0]) + std::abs(c[1]);
        const double row1 = std::abs(c[2]) + std::abs(c[3]);
        maxGain = std::fmax(maxGain, std::fmax(row0, row1));
        const uint64_t k = kd / r;
        if (kd % r == 0u && k >= lo && k <= hi) {
            const Cx h00 = h[k * 4 + 0], h01 = h[k * 4 + 1], h10 = h[k * 4 + 2], h11 = h[k * 4 + 3];
            // Ears from input 0: E[e][0] = H[e][0] C[0][0] + H[e][1] C[1][0]; from input 1 likewise.
            const Cx e00 = h00 * c[0] + h01 * c[2], e10 = h10 * c[0] + h11 * c[2];
            const Cx e01 = h00 * c[1] + h01 * c[3], e11 = h10 * c[1] + h11 * c[3];
            own += std::norm(e00) + std::norm(e11);
            other += std::norm(e10) + std::norm(e01);
        }
    }
    info.tap_count = taps;
    info.latency_frames = m;
    info.grid_size = static_cast<uint32_t>(n);
    info.regularisation = beta;
    info.max_gain_db = 20.0 * std::log10(std::fmax(maxGain, 1e-300));
    info.gain_bound_db = n60_xtc_gain_bound_db(beta, a);
    info.headroom_db = std::fmax(info.gain_bound_db, info.max_gain_db) + kRippleDb;
    info.predicted_separation_db = other > 0.0 ? 10.0 * std::log10(own / other) : 300.0;
    return N60_XTC_OK;
}

bool infoOk(const n60_xtc_info *info) { return info == nullptr || info->struct_size >= sizeof(n60_xtc_info); }

void finishInfo(n60_xtc_info *dst, const n60_xtc_info &src) {
    if (dst == nullptr) return;
    *dst = src;
    dst->struct_size = static_cast<uint32_t>(sizeof(n60_xtc_info));
}

}  // namespace

extern "C" {

uint32_t n60_xtc_abi_version(void) { return N60_XTC_ABI_VERSION; }

int32_t n60_xtc_defaults(double sample_rate, n60_xtc_options *out) {
    if (out == nullptr) return N60_XTC_ERR_ARGUMENT;
    if (!rateOk(sample_rate)) return N60_XTC_ERR_RATE;
    *out = n60_xtc_options{};
    out->struct_size = static_cast<uint32_t>(sizeof(n60_xtc_options));
    out->sample_rate = sample_rate;
    uint64_t taps = nextPow2(static_cast<uint64_t>(std::ceil(N60_XTC_DEFAULT_SECONDS * sample_rate)));
    if (taps < N60_XTC_MIN_TAPS) taps = N60_XTC_MIN_TAPS;
    if (taps > N60_XTC_MAX_TAPS) taps = N60_XTC_MAX_TAPS;
    out->tap_count = static_cast<uint32_t>(taps);
    out->regularisation = N60_XTC_DEFAULT_REGULARISATION;
    out->strength = 1.0;
    return N60_XTC_OK;
}

int32_t n60_xtc_geometry_symmetric(double half_angle_deg, double distance_m, n60_xtc_geometry *out) {
    if (out == nullptr || !std::isfinite(half_angle_deg) || !std::isfinite(distance_m)) return N60_XTC_ERR_ARGUMENT;
    if (half_angle_deg <= 0.0 || half_angle_deg >= 90.0 || distance_m <= 0.0) return N60_XTC_ERR_GEOMETRY;
    *out = n60_xtc_geometry{};
    out->struct_size = static_cast<uint32_t>(sizeof(n60_xtc_geometry));
    const double t = half_angle_deg * kPi / 180.0;
    out->left_x_m = -distance_m * std::sin(t);
    out->left_y_m = distance_m * std::cos(t);
    out->right_x_m = distance_m * std::sin(t);
    out->right_y_m = distance_m * std::cos(t);
    out->ear_spacing_m = N60_XTC_DEFAULT_EAR_SPACING_M;
    out->speed_of_sound_m_s = N60_XTC_SPEED_OF_SOUND_M_S;
    return N60_XTC_OK;
}

double n60_xtc_gain_bound_db(double regularisation, double strength) {
    if (!(regularisation > 0.0)) return INFINITY;
    const double a = std::fmin(1.0, std::fmax(0.0, strength));
    const double g = a * std::sqrt(2.0) / (2.0 * std::sqrt(regularisation)) + (1.0 - a);
    return 20.0 * std::log10(g);
}

int32_t n60_xtc_design_model(const n60_xtc_options *options, const n60_xtc_geometry *geometry, float *filters_out,
                             uint64_t capacity, n60_xtc_info *info) {
    const int32_t rc = checkOptions(options);
    if (rc != N60_XTC_OK) return rc;
    if (geometry == nullptr || filters_out == nullptr || geometry->struct_size < sizeof(n60_xtc_geometry) || !infoOk(info)) {
        return N60_XTC_ERR_ARGUMENT;
    }
    if (capacity < 4ull * options->tap_count) return N60_XTC_ERR_CAPACITY;
    const n60_xtc_geometry &g = *geometry;
    const double vals[6] = {g.left_x_m, g.left_y_m, g.right_x_m, g.right_y_m, g.ear_spacing_m, g.speed_of_sound_m_s};
    for (double v : vals) {
        if (!std::isfinite(v)) return N60_XTC_ERR_GEOMETRY;
    }
    if (g.ear_spacing_m < 0.05 || g.ear_spacing_m > 0.40) return N60_XTC_ERR_GEOMETRY;
    if (g.speed_of_sound_m_s < 300.0 || g.speed_of_sound_m_s > 400.0) return N60_XTC_ERR_GEOMETRY;
    // Both speakers in front of the ear line, the left one left of the right one, each at least 0.3 m and at most
    // 20 m from the head centre.
    if (g.left_y_m <= 0.05 || g.right_y_m <= 0.05 || g.left_x_m >= g.right_x_m) return N60_XTC_ERR_GEOMETRY;
    const double dl = std::hypot(g.left_x_m, g.left_y_m), dr = std::hypot(g.right_x_m, g.right_y_m);
    if (dl < 0.3 || dr < 0.3 || dl > 20.0 || dr > 20.0) return N60_XTC_ERR_GEOMETRY;
    const double earX[2] = {-0.5 * g.ear_spacing_m, 0.5 * g.ear_spacing_m};
    const double spX[2] = {g.left_x_m, g.right_x_m};
    const double spY[2] = {g.left_y_m, g.right_y_m};
    double r[2][2];
    double rMin = INFINITY;
    for (int e = 0; e < 2; ++e) {
        for (int s = 0; s < 2; ++s) {
            r[e][s] = std::hypot(spX[s] - earX[e], spY[s]);
            rMin = std::fmin(rMin, r[e][s]);
        }
    }
    const uint64_t n = 2ull * options->tap_count;
    const uint64_t bins = n / 2 + 1;
    Plant h(bins * 4);
    const double fs = options->sample_rate;
    for (uint64_t k = 0; k < bins; ++k) {
        const double w = 2.0 * kPi * static_cast<double>(k) * fs / static_cast<double>(n);
        for (int e = 0; e < 2; ++e) {
            for (int s = 0; s < 2; ++s) {
                const double tau = (r[e][s] - rMin) / g.speed_of_sound_m_s;
                h[k * 4 + static_cast<uint64_t>(e * 2 + s)] = (rMin / r[e][s]) * Cx(std::cos(w * tau), -std::sin(w * tau));
            }
        }
    }
    const double scale = levelScale(h, fs, n);
    if (scale <= 0.0) return N60_XTC_ERR_UNUSABLE;
    for (auto &v : h) v *= scale;
    n60_xtc_info res{};
    res.plant_scale = scale;
    const int32_t d = designFromPlant(*options, h, n, filters_out, res);
    if (d != N60_XTC_OK) return d;
    finishInfo(info, res);
    return N60_XTC_OK;
}

int32_t n60_xtc_design_measured(const n60_xtc_options *options, const n60_xtc_responses *responses, float *filters_out,
                                uint64_t capacity, n60_xtc_info *info) {
    const int32_t rc = checkOptions(options);
    if (rc != N60_XTC_OK) return rc;
    if (responses == nullptr || filters_out == nullptr || responses->struct_size < sizeof(n60_xtc_responses) ||
        !infoOk(info)) {
        return N60_XTC_ERR_ARGUMENT;
    }
    const float *ir[4] = {responses->left_speaker_left_ear, responses->right_speaker_left_ear,
                          responses->left_speaker_right_ear, responses->right_speaker_right_ear};  // H[e][s] order
    for (const float *p : ir) {
        if (p == nullptr) return N60_XTC_ERR_ARGUMENT;
    }
    if (capacity < 4ull * options->tap_count) return N60_XTC_ERR_CAPACITY;
    const uint32_t len = responses->length;
    if (len == 0 || len > N60_XTC_MAX_RESPONSE_FRAMES) return N60_XTC_ERR_UNUSABLE;
    // Common onset of the four responses.
    double peak = 0.0;
    for (const float *p : ir) {
        for (uint32_t i = 0; i < len; ++i) {
            const double v = std::fabs(static_cast<double>(p[i]));
            if (!std::isfinite(v)) return N60_XTC_ERR_UNUSABLE;
            peak = std::fmax(peak, v);
        }
    }
    if (!(peak > 0.0)) return N60_XTC_ERR_UNUSABLE;
    uint32_t first = len;
    for (const float *p : ir) {
        for (uint32_t i = 0; i < len && i < first; ++i) {
            if (std::fabs(static_cast<double>(p[i])) >= kOnsetThreshold * peak) {
                first = i;
                break;
            }
        }
    }
    const uint32_t guard = static_cast<uint32_t>(std::floor(kOnsetGuardSeconds * options->sample_rate + 0.5));
    const uint32_t onset = first > guard ? first - guard : 0u;
    const uint64_t used = static_cast<uint64_t>(len - onset);
    const uint64_t n = nextPow2(std::max<uint64_t>(2ull * options->tap_count, used + options->tap_count));
    const uint64_t bins = n / 2 + 1;
    Plant h(bins * 4);
    std::vector<double> pad(n, 0.0);
    std::vector<Cplx> spec;
    for (int f = 0; f < 4; ++f) {
        for (uint64_t i = 0; i < n; ++i) pad[i] = i < used ? static_cast<double>(ir[f][onset + i]) : 0.0;
        if (!n60::fft::offline::realForward(pad.data(), n, spec)) return N60_XTC_ERR_ALLOC;
        for (uint64_t k = 0; k < bins; ++k) h[k * 4 + static_cast<uint64_t>(f)] = Cx(spec[k].re, spec[k].im);
    }
    const double scale = levelScale(h, options->sample_rate, n);
    if (scale <= 0.0) return N60_XTC_ERR_UNUSABLE;
    for (auto &v : h) v *= scale;
    n60_xtc_info res{};
    res.plant_scale = scale;
    res.onset_frames = onset;
    const int32_t d = designFromPlant(*options, h, n, filters_out, res);
    if (d != N60_XTC_OK) return d;
    finishInfo(info, res);
    return N60_XTC_OK;
}

}  // extern "C"
