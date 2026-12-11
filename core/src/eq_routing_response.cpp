// E21 S15 part 3g (G107): one response for the routing editor, the boost guard, the crossover alignment and the
// headphone pages, moved from the shell's SpeakerRoutingProtection.swift, SpeakerRoutingEditorModel.swift,
// SpeakerRoutingAlignment.swift, SpeakerRoutingFIRImport.swift, HeadphoneDeviceProfileConfiguration.swift and
// HeadphoneResponseFitting.swift (five copies of the same biquad evaluation).
//
// Sources: the RBJ Audio EQ Cookbook designs the PEQ stage runs (n60_eq_design_section); the frequency response of a
// rational H(z) on the unit circle; the Linkwitz transform (S. Linkwitz, "Active crossover networks for noncoincident
// drivers", JAES 1976, and the 1980 transform note) evaluated in the analog domain at W = 2 fs tan(pi f / fs), which is
// exactly the response of its bilinear design with f0 and fp pre-warped (N60BiquadDesignLinkwitzTransformDeviation,
// n60_xover_linkwitz); an FIR's DTFT by a rotating unit phasor.
//
// Threading and memory: control plane (main or worker thread), never the audio callback. Nothing here allocates,
// locks or throws. Deterministic: fixed evaluation order, no threads, no tables.
#include <climits>
#include <cmath>
#include <cstdint>
#include <cstring>

#include "n60/graph.h"

namespace {

constexpr double kPi = 3.14159265358979323846;

bool validRate(double rate) { return std::isfinite(rate) && rate > 0; }

struct Cx {
    double re, im;
};
inline Cx mul(Cx a, Cx b) { return {a.re * b.re - a.im * b.im, a.re * b.im + a.im * b.re}; }

// One designed band and whether it takes part.
struct Band {
    double c[5];
    bool active;
};

// Designs `spec` with the stage's design; FLOAT rounds the five coefficients to float. Returns false when refused.
bool designBand(const n60_eq_band_spec &spec, double rate, bool asFloat, double *c) {
    if (n60_eq_design_section(spec.type, rate, spec.frequencyHz, spec.gainDb, spec.q, c) != 1) return false;
    if (asFloat) {
        for (int i = 0; i < 5; ++i) {
            const float f = static_cast<float>(c[i]);
            if (!std::isfinite(f)) return false;
            c[i] = static_cast<double>(f);
        }
    }
    return true;
}

// N(e^-jw) and D(e^-jw) of one section.
inline void polynomials(const double *c, double cos1, double sin1, double cos2, double sin2, Cx &num, Cx &den) {
    num = {c[0] + c[1] * cos1 + c[2] * cos2, -(c[1] * sin1 + c[2] * sin2)};
    den = {1 + c[3] * cos1 + c[4] * cos2, -(c[3] * sin1 + c[4] * sin2)};
}

inline Cx divide(Cx n, Cx d, double floor) {
    double m = d.re * d.re + d.im * d.im;
    if (!(m > floor)) m = floor;
    return {(n.re * d.re + n.im * d.im) / m, (n.im * d.re - n.re * d.im) / m};
}

// The cascade of `bands` at one frequency. Returns false on a STRICT failure.
bool bandsAt(const n60_eq_band_spec *bands, uint32_t bandCount, double rate, uint32_t options, double hz, Cx &h,
             double &db) {
    const bool strict = (options & N60_EQ_BANDS_STRICT) != 0;
    const bool asFloat = (options & N60_EQ_BANDS_FLOAT) != 0;
    h = {1, 0};
    db = 0;
    if (strict && !(std::isfinite(hz) && hz > 0 && hz < rate / 2)) return false;
    const double w = 2 * kPi * hz / rate;
    const double cos1 = std::cos(w), sin1 = std::sin(w), cos2 = std::cos(2 * w), sin2 = std::sin(2 * w);
    for (uint32_t b = 0; b < bandCount; ++b) {
        if (bands[b].flags & N60_EQ_BAND_SKIP) continue;
        double c[5];
        if (!designBand(bands[b], rate, asFloat, c)) {
            if (strict) return false;
            continue;
        }
        Cx num, den;
        polynomials(c, cos1, sin1, cos2, sin2, num, den);
        const double n2 = num.re * num.re + num.im * num.im;
        const double d2 = den.re * den.re + den.im * den.im;
        if (strict && !(std::isfinite(n2) && std::isfinite(d2) && n2 > 1e-24 && d2 > 1e-24)) return false;
        h = mul(h, divide(num, den, 1e-30));
        double ratio = n2 / (d2 > 1e-30 ? d2 : 1e-30);
        if (!(ratio > 1e-24)) ratio = 1e-24;
        db += 10 * std::log10(ratio);
    }
    return true;
}

// The pre-warped analog Linkwitz transform at hz; false when hz is outside (0, fs / 2).
bool linkwitzAt(double rate, double f0, double q0, double fp, double qp, double hz, Cx &h) {
    h = {1, 0};
    if (!(std::isfinite(hz) && hz > 0 && hz < rate / 2)) return false;
    const auto warp = [rate](double f) { return 2 * rate * std::tan(kPi * f / rate); };
    const double w = warp(hz), w0 = warp(f0), wp = warp(fp);
    const Cx num = {w0 * w0 - w * w, (w0 / q0) * w};
    const Cx den = {wp * wp - w * w, (wp / qp) * w};
    h = divide(num, den, 1e-300);
    return true;
}

bool linkwitzValid(double rate, double f0, double q0, double fp, double qp) {
    const auto positive = [](double x) { return std::isfinite(x) && x > 0; };
    return positive(f0) && positive(fp) && positive(q0) && positive(qp) && f0 < rate / 2 && fp < rate / 2;
}

double magnitudeDb(Cx h, double floor) {
    double m = std::sqrt(h.re * h.re + h.im * h.im);
    if (!(m > floor)) m = floor;
    return 20 * std::log10(m);
}

}  // namespace

extern "C" {

int32_t n60_eq_bands_response(const n60_eq_band_spec *bands, uint32_t bandCount, double sampleRate, uint32_t options,
                              const double *frequencies, uint32_t count, double *outRe, double *outIm, double *outDb) {
    if ((bands == nullptr && bandCount > 0) || (frequencies == nullptr && count > 0) || !validRate(sampleRate)) return 0;
    for (uint32_t i = 0; i < count; ++i) {
        Cx h;
        double db;
        if (!bandsAt(bands, bandCount, sampleRate, options, frequencies[i], h, db)) return 0;
        if (outRe) outRe[i] = h.re;
        if (outIm) outIm[i] = h.im;
        if (outDb) outDb[i] = db;
    }
    return 1;
}

int32_t n60_eq_linkwitz_response(double sampleRate, double f0Hz, double q0, double fpHz, double qp,
                                 const double *frequencies, uint32_t count, double *outRe, double *outIm,
                                 double *outDb) {
    if ((frequencies == nullptr && count > 0) || !validRate(sampleRate) || !linkwitzValid(sampleRate, f0Hz, q0, fpHz, qp))
        return 0;
    for (uint32_t i = 0; i < count; ++i) {
        Cx h;
        linkwitzAt(sampleRate, f0Hz, q0, fpHz, qp, frequencies[i], h);
        if (outRe) outRe[i] = h.re;
        if (outIm) outIm[i] = h.im;
        if (outDb) outDb[i] = magnitudeDb(h, 1e-12);
    }
    return 1;
}

int32_t n60_eq_fir_delayed_response(const float *taps, uint32_t tapCount, double sampleRate, double delayFrames,
                                    const double *frequencies, uint32_t count, double *outRe, double *outIm) {
    if (taps == nullptr || tapCount == 0 || (frequencies == nullptr && count > 0) || outRe == nullptr ||
        outIm == nullptr || !validRate(sampleRate) || !std::isfinite(delayFrames))
        return 0;
    for (uint32_t i = 0; i < count; ++i) {
        const double hz = frequencies[i];
        if (!(std::isfinite(hz) && hz > 0)) {
            outRe[i] = 1;
            outIm[i] = 0;
            continue;
        }
        const double w = 2 * kPi * hz / sampleRate;
        const double stepRe = std::cos(w), stepIm = -std::sin(w);  // e^{-jw} per tap
        double rotRe = 1, rotIm = 0, re = 0, im = 0;
        for (uint32_t k = 0; k < tapCount; ++k) {
            const double t = static_cast<double>(taps[k]);
            re += t * rotRe;
            im += t * rotIm;
            const double nextRe = rotRe * stepRe - rotIm * stepIm;
            rotIm = rotRe * stepIm + rotIm * stepRe;
            rotRe = nextRe;
        }
        // e^{+jw delay}: take the declared delay out.
        const double aRe = std::cos(w * delayFrames), aIm = std::sin(w * delayFrames);
        outRe[i] = re * aRe - im * aIm;
        outIm[i] = re * aIm + im * aRe;
    }
    return 1;
}

uint32_t n60_eq_fir_peak_index(const float *taps, uint32_t tapCount) {
    if (taps == nullptr) return 0;
    uint32_t best = 0;
    float peak = 0;
    for (uint32_t k = 0; k < tapCount; ++k) {
        const float a = std::fabs(taps[k]);
        if (a > peak) {
            peak = a;
            best = k;
        }
    }
    return best;
}

int32_t n60_eq_ways_response(const n60_eq_way_spec *ways, uint32_t wayCount, double sampleRate,
                             const double *frequencies, uint32_t count, double *outRe, double *outIm) {
    if ((ways == nullptr && wayCount > 0) || (frequencies == nullptr && count > 0) || outRe == nullptr ||
        outIm == nullptr || !validRate(sampleRate))
        return 0;
    for (uint32_t w = 0; w < wayCount; ++w) {
        const n60_eq_way_spec &way = ways[w];
        if (way.structSize < sizeof(n60_eq_way_spec) || way.filterSectionCount > 64 ||
            (way.filterSections == nullptr && way.filterSectionCount > 0) ||
            (way.bands == nullptr && way.bandCount > 0) || ((way.firRe == nullptr) != (way.firIm == nullptr)))
            return 0;
    }
    for (uint32_t i = 0; i < count; ++i) {
        const double hz = frequencies[i];
        const double omega = 2 * kPi * hz / sampleRate;
        const double cos1 = std::cos(omega), sin1 = std::sin(omega);
        const double cos2 = std::cos(2 * omega), sin2 = std::sin(2 * omega);
        Cx sum = {0, 0};
        for (uint32_t w = 0; w < wayCount; ++w) {
            const n60_eq_way_spec &way = ways[w];
            Cx h = {1, 0};
            for (uint32_t s = 0; s < way.filterSectionCount; ++s) {
                Cx num, den;
                polynomials(way.filterSections + 5 * s, cos1, sin1, cos2, sin2, num, den);
                h = mul(h, divide(num, den, 1e-300));
            }
            if ((way.flags & N60_EQ_WAY_FILTERS_ZERO_PHASE) && way.filterSectionCount > 0)
                h = {std::sqrt(h.re * h.re + h.im * h.im), 0};
            Cx eq;
            double unusedDb;
            bandsAt(way.bands, way.bandCount, sampleRate, 0, hz, eq, unusedDb);
            h = mul(h, eq);
            if (way.flags & N60_EQ_WAY_LINKWITZ) {
                const double *l = way.linkwitz;
                Cx lt;
                if (linkwitzValid(sampleRate, l[0], l[1], l[2], l[3]) && linkwitzAt(sampleRate, l[0], l[1], l[2], l[3], hz, lt))
                    h = mul(h, lt);
            }
            if (way.firRe) h = mul(h, {way.firRe[i], way.firIm[i]});
            double gain = std::pow(10.0, way.gainDb / 20);
            if (way.flags & N60_EQ_WAY_INVERT) gain = -gain;
            sum.re += h.re * gain;
            sum.im += h.im * gain;
        }
        outRe[i] = sum.re;
        outIm[i] = sum.im;
    }
    return 1;
}

int32_t n60_eq_complex_db(const double *re, const double *im, uint32_t count, double floorMagnitude, double *outDb) {
    if ((re == nullptr || im == nullptr || outDb == nullptr) && count > 0) return 0;
    if (!std::isfinite(floorMagnitude) || !(floorMagnitude > 0)) return 0;
    for (uint32_t i = 0; i < count; ++i) outDb[i] = magnitudeDb({re[i], im[i]}, floorMagnitude);
    return 1;
}

int32_t n60_eq_grid_peak(const double *grid, const double *a, const double *b, uint32_t count, double lowHz,
                         double highHz, int32_t highInclusive, double *outPeak) {
    if (grid == nullptr || a == nullptr || count > static_cast<uint32_t>(INT32_MAX)) return -1;
    int32_t best = -1;
    double peak = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const double hz = grid[i];
        if (!(hz >= lowHz) || !(highInclusive ? hz <= highHz : hz < highHz)) continue;
        const double v = a[i] + (b ? b[i] : 0);
        if (!std::isfinite(v)) continue;
        if (best < 0 || v > peak) {
            best = static_cast<int32_t>(i);
            peak = v;
        }
    }
    if (outPeak && best >= 0) *outPeak = peak;
    return best;
}

int32_t n60_eq_level_fit_curve(const double *curve, const double *reference, const double *grid, uint32_t count,
                               double lowHz, double highHz, double referenceFloor, double *outShifted,
                               double *outMaxDeviation) {
    if ((curve == nullptr || reference == nullptr || grid == nullptr || outShifted == nullptr) && count > 0) return 0;
    if (outMaxDeviation == nullptr) return 0;
    double sum = 0;
    uint32_t used = 0;
    for (uint32_t i = 0; i < count; ++i) {
        if (grid[i] >= lowHz && grid[i] <= highHz && reference[i] > referenceFloor) {
            sum += reference[i] - curve[i];
            ++used;
        }
    }
    const double offset = used > 0 ? sum / used : 0;
    double worst = 0;
    for (uint32_t i = 0; i < count; ++i) {
        outShifted[i] = curve[i] + offset;
        if (used > 0 && grid[i] >= lowHz && grid[i] <= highHz && reference[i] > referenceFloor) {
            const double d = std::fabs(reference[i] - outShifted[i]);
            if (d > worst) worst = d;
        }
    }
    *outMaxDeviation = worst;
    return 1;
}

}  // extern "C"
