// E21 S15 part 3b (G95): the Equalizer page's drawn response and headroom maths, moved from the shell's
// EQFilterAnalysis.swift, EQHeadroomPredictor.swift and ProductionEQResponseMath (ProductionEqualizerView.swift).
//
// Sources: the frequency response of a rational H(z) evaluated on the unit circle; phase as arg(N) - arg(D) per
// section, unwrapped along the grid; group delay tau(w) = -dphi/dw = Re[sum k c_k e^-jwk / sum c_k e^-jwk] for the
// numerator minus the same for the denominator (Oppenheim and Schafer, "Discrete-Time Signal Processing", group delay
// of a rational system); the impulse response by running the cascade in transposed direct form II. The headroom rule
// is documented in n60/graph.h.
//
// Part 3c (G102) adds the A/B comparison's pink-noise loudness match (EQComparison.swift; K-weighting per ITU-R
// BS.1770-4, pink noise as a flat weight per log-frequency point) and the analysis views' log grid and peak decimation
// (EQFilterAnalysis.swift).
//
// Threading and memory: control plane (main or worker thread), never the audio callback. Nothing here allocates,
// locks or throws. Deterministic: fixed evaluation order, no threads, no tables.
#include <cmath>
#include <cstdint>

#include "measure/kweighting.hpp"
#include "n60/graph.h"

namespace {

constexpr double kPi = 3.14159265358979323846;

struct Cx {
    double re, im;
};
inline Cx add(Cx a, Cx b) { return {a.re + b.re, a.im + b.im}; }
inline Cx sub(Cx a, Cx b) { return {a.re - b.re, a.im - b.im}; }
inline Cx mul(Cx a, Cx b) { return {a.re * b.re - a.im * b.im, a.re * b.im + a.im * b.re}; }
inline Cx divide(Cx a, Cx d) {
    const double n = d.re * d.re + d.im * d.im;
    return {(a.re * d.re + a.im * d.im) / n, (a.im * d.re - a.re * d.im) / n};
}
inline double magnitude(Cx a) { return std::hypot(a.re, a.im); }

bool validRate(double rate) { return std::isfinite(rate) && rate > 0; }

// The dB magnitude of one section at omega, 0 where either polynomial is vanishingly small or not finite (the drawn
// curve's long-standing guard).
double sectionDb(const double *c, double omega) {
    const double cos1 = std::cos(omega), sin1 = std::sin(omega);
    const double cos2 = std::cos(2 * omega), sin2 = std::sin(2 * omega);
    const double nr = c[0] + c[1] * cos1 + c[2] * cos2;
    const double ni = -c[1] * sin1 - c[2] * sin2;
    const double dr = 1 + c[3] * cos1 + c[4] * cos2;
    const double di = -c[3] * sin1 - c[4] * sin2;
    const double num = nr * nr + ni * ni;
    const double den = dr * dr + di * di;
    if (!std::isfinite(num) || !std::isfinite(den) || num <= 1.0e-20 || den <= 1.0e-20) return 0;
    return 10 * std::log10(num / den);
}

// Re[sum k c_k e^-jwk / sum c_k e^-jwk] over three coefficients; 0 where the polynomial vanishes.
double polynomialDelay(double c0, double c1, double c2, double omega) {
    const double c[3] = {c0, c1, c2};
    double vr = 0, vi = 0, wr = 0, wi = 0;
    for (int k = 0; k < 3; ++k) {
        const double re = c[k] * std::cos(omega * k);
        const double im = -c[k] * std::sin(omega * k);
        vr += re;
        vi += im;
        wr += k * re;
        wi += k * im;
    }
    const double power = vr * vr + vi * vi;
    if (!(power > 1.0e-24)) return 0;
    return (wr * vr + wi * vi) / power;
}

// Unwraps `value` against `previous` by whole turns, carrying the running `offset`.
inline double unwrap(double raw, double previous, double &offset, bool first) {
    double value = raw + offset;
    if (!first && std::isfinite(value) && std::isfinite(previous)) {
        while (value - previous > kPi) { offset -= 2 * kPi; value -= 2 * kPi; }
        while (value - previous < -kPi) { offset += 2 * kPi; value += 2 * kPi; }
    }
    return value;
}

// The complex product of a cascade at omega.
Cx cascade(const double *sections, uint32_t count, double omega) {
    const Cx z1{std::cos(omega), -std::sin(omega)};
    const Cx z2 = mul(z1, z1);
    Cx total{1, 0};
    for (uint32_t s = 0; s < count; ++s) {
        const double *c = sections + 5 * static_cast<uint64_t>(s);
        const Cx numerator{c[0] + c[1] * z1.re + c[2] * z2.re, c[1] * z1.im + c[2] * z2.im};
        const Cx denominator{1 + c[3] * z1.re + c[4] * z2.re, c[3] * z1.im + c[4] * z2.im};
        total = mul(total, divide(numerator, denominator));
    }
    return total;
}

bool sectionsOk(const double *sections, uint32_t count) { return count == 0 || sections != nullptr; }

// |H(e^jw)|^2 of the K-weighting (shelf then RLB high-pass) as the loudness meter designs it at `rate`.
double kWeightingPower(const n60::measure_detail::KWeighting &k, double omega) {
    const double sections[10] = {k.shelf.b0, k.shelf.b1, k.shelf.b2, k.shelf.a1, k.shelf.a2,
                                 k.hp.b0,    k.hp.b1,    k.hp.b2,    k.hp.a1,    k.hp.a2};
    const Cx h = cascade(sections, 2, omega);
    return h.re * h.re + h.im * h.im;
}

}  // namespace

extern "C" {

int32_t n60_eq_response_magnitude_db(const double *sections, uint32_t sectionCount, double sampleRate,
                                     const double *frequencies, uint32_t count, double *outDb) {
    if (!sectionsOk(sections, sectionCount) || (count > 0 && (frequencies == nullptr || outDb == nullptr))) return 0;
    for (uint32_t i = 0; i < count; ++i) {
        const double f = frequencies[i];
        if (!validRate(sampleRate) || !(f > 0) || !(f < sampleRate * 0.5)) {
            outDb[i] = 0;
            continue;
        }
        const double omega = 2 * kPi * f / sampleRate;
        double total = 0;
        for (uint32_t s = 0; s < sectionCount; ++s) total += sectionDb(sections + 5 * static_cast<uint64_t>(s), omega);
        outDb[i] = std::fmin(std::fmax(total, -N60_EQ_RESPONSE_CLAMP_DB), N60_EQ_RESPONSE_CLAMP_DB);
    }
    return 1;
}

int32_t n60_eq_response_phase(const double *sections, uint32_t sectionCount, double sampleRate,
                              const double *frequencies, uint32_t count, double *outRadians) {
    if (!validRate(sampleRate) || !sectionsOk(sections, sectionCount) ||
        (count > 0 && (frequencies == nullptr || outRadians == nullptr)))
        return 0;
    for (uint32_t i = 0; i < count; ++i) outRadians[i] = 0;
    for (uint32_t s = 0; s < sectionCount; ++s) {
        const double *c = sections + 5 * static_cast<uint64_t>(s);
        double previous = 0, offset = 0;
        for (uint32_t i = 0; i < count; ++i) {
            const double omega = 2 * kPi * frequencies[i] / sampleRate;
            const double cos1 = std::cos(omega), sin1 = std::sin(omega);
            const double cos2 = std::cos(2 * omega), sin2 = std::sin(2 * omega);
            const double raw = std::atan2(-c[1] * sin1 - c[2] * sin2, c[0] + c[1] * cos1 + c[2] * cos2) -
                               std::atan2(-c[3] * sin1 - c[4] * sin2, 1 + c[3] * cos1 + c[4] * cos2);
            const double value = unwrap(raw, previous, offset, i == 0);
            previous = value;
            outRadians[i] += value;
        }
    }
    return 1;
}

int32_t n60_eq_response_group_delay(const double *sections, uint32_t sectionCount, double sampleRate,
                                    const double *frequencies, uint32_t count, double *outSamples) {
    if (!validRate(sampleRate) || !sectionsOk(sections, sectionCount) ||
        (count > 0 && (frequencies == nullptr || outSamples == nullptr)))
        return 0;
    for (uint32_t i = 0; i < count; ++i) {
        const double omega = 2 * kPi * frequencies[i] / sampleRate;
        double samples = 0;
        for (uint32_t s = 0; s < sectionCount; ++s) {
            const double *c = sections + 5 * static_cast<uint64_t>(s);
            samples += polynomialDelay(c[0], c[1], c[2], omega) - polynomialDelay(1, c[3], c[4], omega);
        }
        outSamples[i] = samples;
    }
    return 1;
}

int32_t n60_eq_response_impulse(const double *sections, uint32_t sectionCount, uint32_t length, int32_t cumulative,
                                double *out) {
    if (!sectionsOk(sections, sectionCount) || (length > 0 && out == nullptr)) return 0;
    if (length == 0) return 1;
    out[0] = 1;
    for (uint32_t n = 1; n < length; ++n) out[n] = 0;
    for (uint32_t s = 0; s < sectionCount; ++s) {
        const double *c = sections + 5 * static_cast<uint64_t>(s);
        double z1 = 0, z2 = 0;
        for (uint32_t n = 0; n < length; ++n) {
            const double x = out[n];
            const double y = c[0] * x + z1;
            z1 = c[1] * x - c[3] * y + z2;
            z2 = c[2] * x - c[4] * y;
            out[n] = y;
        }
    }
    if (cumulative != 0) {
        double sum = 0;
        for (uint32_t n = 0; n < length; ++n) {
            sum += out[n];
            out[n] = sum;
        }
    }
    return 1;
}

double n60_eq_response_dc_gain(const double *sections, uint32_t sectionCount) {
    if (!sectionsOk(sections, sectionCount)) return 1;
    double gain = 1;
    for (uint32_t s = 0; s < sectionCount; ++s) {
        const double *c = sections + 5 * static_cast<uint64_t>(s);
        const double denominator = 1 + c[3] + c[4];
        if (!(std::fabs(denominator) > 1.0e-30)) continue;
        gain *= (c[0] + c[1] + c[2]) / denominator;
    }
    return gain;
}

int32_t n60_eq_response_complex(const double *sections, uint32_t sectionCount, double sampleRate,
                                const double *frequencies, uint32_t count, double *outRe, double *outIm) {
    if (!validRate(sampleRate) || !sectionsOk(sections, sectionCount) ||
        (count > 0 && (frequencies == nullptr || outRe == nullptr || outIm == nullptr)))
        return 0;
    for (uint32_t i = 0; i < count; ++i) {
        const Cx h = cascade(sections, sectionCount, 2 * kPi * frequencies[i] / sampleRate);
        outRe[i] = h.re;
        outIm[i] = h.im;
    }
    return 1;
}

int32_t n60_eq_fir_residual_phase(const float *taps, uint32_t tapCount, double sampleRate, const double *frequencies,
                                  uint32_t count, double *outRadians) {
    if (!validRate(sampleRate) || (tapCount > 0 && taps == nullptr) ||
        (count > 0 && (frequencies == nullptr || outRadians == nullptr)))
        return 0;
    const double delay = tapCount > 0 ? (static_cast<double>(tapCount) - 1) / 2 : 0;
    double previous = 0, offset = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const double omega = 2 * kPi * frequencies[i] / sampleRate;
        // H(w) = sum h[n] e^-jwn by rotating a unit phasor (no trig per tap).
        const double stepRe = std::cos(omega), stepIm = -std::sin(omega);
        double pr = 1, pi = 0, re = 0, im = 0;
        for (uint32_t n = 0; n < tapCount; ++n) {
            const double v = taps[n];
            re += v * pr;
            im += v * pi;
            const double nr = pr * stepRe - pi * stepIm;
            pi = pr * stepIm + pi * stepRe;
            pr = nr;
        }
        const double value = unwrap(std::atan2(im, re) + omega * delay, previous, offset, i == 0);
        previous = value;
        outRadians[i] = value;
    }
    return 1;
}

double n60_eq_fir_dc_gain(const float *taps, uint32_t tapCount) {
    if (taps == nullptr) return 0;
    double sum = 0;
    for (uint32_t n = 0; n < tapCount; ++n) sum += taps[n];
    return sum;
}

uint32_t n60_eq_headroom_grid(double sampleRate, const double *bandCentres, uint32_t centreCount, double *out,
                              uint32_t capacity) {
    if (!validRate(sampleRate) || (centreCount > 0 && bandCentres == nullptr)) return 0;
    const double upper = sampleRate * 0.49;
    const double lowest = N60_EQ_HEADROOM_LOWEST_HZ;
    if (!(upper > lowest)) return 0;
    const double steps = std::ceil(std::log2(upper / lowest) * N60_EQ_HEADROOM_POINTS_PER_OCTAVE);
    const uint32_t gridCount = static_cast<uint32_t>(steps) + 1;
    uint32_t n = 0;
    for (uint32_t i = 0; i < gridCount; ++i, ++n) {
        if (out != nullptr && n < capacity)
            out[n] = std::fmin(upper, lowest * std::pow(2.0, i / N60_EQ_HEADROOM_POINTS_PER_OCTAVE));
    }
    for (uint32_t i = 0; i < centreCount; ++i) {
        const double c = bandCentres[i];
        if (!(c >= lowest && c <= upper)) continue;
        if (out != nullptr && n < capacity) out[n] = c;
        ++n;
    }
    return n;
}

int32_t n60_eq_headroom_predict(const n60_eq_headroom_problem *problem, n60_eq_headroom_result *result) {
    if (problem == nullptr || result == nullptr || problem->structSize < sizeof(n60_eq_headroom_problem) ||
        result->structSize < sizeof(n60_eq_headroom_result))
        return 0;
    result->peakGainDb = 0;
    result->frequencyHz = 0;
    const double rate = problem->sampleRate;
    const uint32_t mode = problem->channelMode;
    if (!validRate(rate) || mode > N60_EQ_HEADROOM_MID_SIDE) return 0;
    const uint32_t laneCount = mode == N60_EQ_HEADROOM_LINKED ? 1 : 2;
    for (uint32_t l = 0; l < laneCount; ++l)
        if (!sectionsOk(problem->lanes[l].sections, problem->lanes[l].sectionCount)) return 0;
    if (problem->groupCount > 0 && problem->groups == nullptr) return 0;
    for (uint32_t g = 0; g < problem->groupCount; ++g)
        if (!sectionsOk(problem->groups[g].sections, problem->groups[g].sectionCount)) return 0;
    if (problem->bandCentreCount > 0 && problem->bandCentres == nullptr) return 0;

    // The grid is walked twice over (1/48 octave, then the band centres), without storing it.
    const double upper = rate * 0.49;
    const double lowest = N60_EQ_HEADROOM_LOWEST_HZ;
    if (!(upper > lowest)) return 1;
    const uint32_t gridCount =
        static_cast<uint32_t>(std::ceil(std::log2(upper / lowest) * N60_EQ_HEADROOM_POINTS_PER_OCTAVE)) + 1;
    double best = -INFINITY;
    double bestFrequency = 0;
    const auto visit = [&](double f) {
        const double omega = 2 * kPi * f / rate;
        double gain;
        const Cx a = cascade(problem->lanes[0].sections, problem->lanes[0].sectionCount, omega);
        if (mode == N60_EQ_HEADROOM_LINKED) {
            gain = magnitude(a);
        } else {
            const Cx b = cascade(problem->lanes[1].sections, problem->lanes[1].sectionCount, omega);
            gain = mode == N60_EQ_HEADROOM_INDEPENDENT ? std::fmax(magnitude(a), magnitude(b))
                                                        : (magnitude(add(a, b)) + magnitude(sub(a, b))) / 2;
        }
        double total = gain;
        for (uint32_t g = 0; g < problem->groupCount; ++g)
            total = std::fmax(total, gain * magnitude(cascade(problem->groups[g].sections, problem->groups[g].sectionCount, omega)));
        if (total > best) {
            best = total;
            bestFrequency = f;
        }
    };
    for (uint32_t i = 0; i < gridCount; ++i)
        visit(std::fmin(upper, lowest * std::pow(2.0, i / N60_EQ_HEADROOM_POINTS_PER_OCTAVE)));
    for (uint32_t i = 0; i < problem->bandCentreCount; ++i) {
        const double c = problem->bandCentres[i];
        if (c >= lowest && c <= upper) visit(c);
    }
    if (std::isfinite(best) && best > 0) {
        result->peakGainDb = 20 * std::log10(best);
        result->frequencyHz = bestFrequency;
    }
    return 1;
}

int32_t n60_eq_fir_response(const float *taps, uint32_t tapCount, uint32_t length, int32_t cumulative, double *out) {
    if ((tapCount > 0 && taps == nullptr) || (length > 0 && out == nullptr)) return 0;
    double sum = 0;
    for (uint32_t n = 0; n < length; ++n) {
        const double v = n < tapCount ? static_cast<double>(taps[n]) : 0.0;
        sum += v;
        out[n] = cumulative != 0 ? sum : v;
    }
    return 1;
}

double n60_eq_kweighting_power(double sampleRate, double hz) {
    if (!validRate(sampleRate) || !std::isfinite(hz)) return 0;
    const n60::measure_detail::KWeighting k(sampleRate);
    return kWeightingPower(k, 2 * kPi * hz / sampleRate);
}

double n60_eq_loudness_match_power(const n60_eq_headroom_lane *lanes, uint32_t laneCount, double sampleRate) {
    if (!validRate(sampleRate) || laneCount == 0 || lanes == nullptr) return 0;
    for (uint32_t l = 0; l < laneCount; ++l)
        if (!sectionsOk(lanes[l].sections, lanes[l].sectionCount)) return 0;
    const double lowest = N60_EQ_LOUDNESS_MATCH_LOWEST_HZ;
    const double upper = std::fmin(N60_EQ_LOUDNESS_MATCH_HIGHEST_HZ, sampleRate * 0.49);
    if (!(upper > lowest)) return 0;
    const double perOctave = N60_EQ_LOUDNESS_MATCH_POINTS_PER_OCTAVE;
    const uint32_t steps = static_cast<uint32_t>(std::ceil(std::log2(upper / lowest) * perOctave));
    const n60::measure_detail::KWeighting k(sampleRate);
    double total = 0;
    for (uint32_t i = 0; i <= steps; ++i) {
        const double f = std::fmin(upper, lowest * std::pow(2.0, i / perOctave));
        const double omega = 2 * kPi * f / sampleRate;
        double eq = 0;
        for (uint32_t l = 0; l < laneCount; ++l) {
            const Cx h = cascade(lanes[l].sections, lanes[l].sectionCount, omega);
            eq += h.re * h.re + h.im * h.im;
        }
        total += kWeightingPower(k, omega) * (eq / laneCount);
    }
    return total;
}

double n60_eq_loudness_match_difference_db(double powerA, double powerB) {
    if (!std::isfinite(powerA) || !std::isfinite(powerB) || !(powerA > 0) || !(powerB > 0)) return 0;
    return 10 * std::log10(powerA / powerB);
}

uint32_t n60_eq_display_log_grid(double lower, double upper, uint32_t count, double *out) {
    if (out == nullptr || count == 0) return 0;
    if (count < 2 || !(lower > 0) || !(upper > lower) || !std::isfinite(upper)) {
        out[0] = lower;
        return 1;
    }
    const double ratio = std::log(upper / lower);
    for (uint32_t i = 0; i < count; ++i) out[i] = lower * std::exp(ratio * i / static_cast<double>(count - 1));
    return count;
}

uint32_t n60_eq_display_peak_decimate(const double *samples, uint64_t length, uint32_t points, double *outValues,
                                      uint64_t *outFirstIndex) {
    if (samples == nullptr || outValues == nullptr || length == 0) return 0;
    const uint64_t wanted = points < 2 ? 2 : points;
    const uint64_t count = wanted < length ? wanted : length;
    // floor(p x length / count) without a 64-bit overflow: p q + floor(p r / count) with length = q count + r, where
    // p r < count^2 <= 2^64.
    const uint64_t q = length / count, r = length % count;
    const auto edge = [&](uint64_t p) { return p * q + (p * r) / count; };
    for (uint64_t p = 0; p < count; ++p) {
        const uint64_t lo = edge(p);
        uint64_t hi = edge(p + 1);
        if (hi < lo + 1) hi = lo + 1;
        if (hi > length) hi = length;
        double best = samples[lo];
        for (uint64_t n = lo; n < hi; ++n)
            if (std::fabs(samples[n]) > std::fabs(best)) best = samples[n];
        outValues[p] = best;
        if (outFirstIndex != nullptr) outFirstIndex[p] = lo;
    }
    return static_cast<uint32_t>(count);
}

}  // extern "C"
