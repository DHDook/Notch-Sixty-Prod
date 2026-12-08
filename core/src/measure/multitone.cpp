// E11 S12: multitone distortion (n60/measure.h v8, "Multitone distortion").
//
// Off-thread measurement maths, not a graph stage: allocates (spectra, window, accumulators), never throws, no locks,
// deterministic (seeded PCG32 phases, bins and periods summed in index order).
//
// Derivation. One period of N samples holds tones only on odd DFT bins b_k with equal magnitude, so the signal is
// exactly periodic in N and every tone sits on a bin. A memoryless second-order product of two odd-bin tones lands on an
// even bin (b_i +- b_j), which is never a tone; third-order products land on odd bins, most of them between tones
// because the tones are sparse (log spaced, at least 2 guard + 3 bins apart). So the power in the bins between two tones
// is the distortion plus noise the speaker adds near that frequency, at this drive level and with a music-like crest
// factor, which a single sweep does not show (IEC 60268-21 section 22.4, multitone intermodulation; the gap method is
// the standard "distortion and noise between tones" reading).
//
// Analysis: the microphone may run on its own clock, so the capture is not exactly N-periodic. Each period is windowed
// with a 4-term Blackman-Harris window (sidelobes below -92 dB) and the power spectra are averaged over the periods. A
// tone owns its bin +- guard_bins (the window's main lobe is +-4 bins, plus drift); the rest of each gap is distortion
// and noise. Tone power is referred to a full-scale sine, whose windowed power summed over its main lobe is
// N sum(w^2) / 4 (Parseval).
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <new>
#include <vector>

#include "n60/measure.h"
#include "offline_fft.hpp"

namespace {

using n60::fft::offline::Cplx;

constexpr double kPi = 3.14159265358979323846;
constexpr uint32_t kPeriodMin = 4096u;
constexpr uint32_t kPeriodMax = 1u << 21;
constexpr uint32_t kPhaseCandidates = 4u;  // seeds tried; the lowest crest factor wins

bool isPow2(uint32_t v) { return v != 0 && (v & (v - 1)) == 0; }

bool validParams(const n60_measure_multitone_params *p) {
    if (p == nullptr || p->struct_size < sizeof(n60_measure_multitone_params)) return false;
    const double fs = p->sample_rate;
    if (!std::isfinite(fs) || fs < 8000.0 || fs > 768000.0) return false;
    if (!isPow2(p->period_frames) || p->period_frames < kPeriodMin || p->period_frames > kPeriodMax) return false;
    if (!std::isfinite(p->low_hz) || !std::isfinite(p->high_hz) || p->low_hz < 1.0 || p->high_hz > 0.45 * fs ||
        !(p->high_hz >= 2.0 * p->low_hz))
        return false;
    if (p->tones_per_octave < 1u || p->tones_per_octave > 24u) return false;
    if (p->guard_bins < 2u || p->guard_bins > 16u) return false;
    if (!std::isfinite(p->peak_dbfs) || p->peak_dbfs > 0.0 || p->peak_dbfs < -120.0) return false;
    return true;
}

// PCG32 (O'Neill 2014, the published XSH-RR output function), as excitation.cpp uses, with its own stream.
struct Pcg32 {
    uint64_t state = 0;
    uint64_t inc = 0;
    Pcg32(uint64_t seed, uint64_t stream) {
        inc = (stream << 1u) | 1u;
        next();
        state += seed;
        next();
    }
    uint32_t next() {
        const uint64_t old = state;
        state = old * 6364136223846793005ULL + inc;
        const auto xorshifted = static_cast<uint32_t>(((old >> 18u) ^ old) >> 27u);
        const auto rot = static_cast<uint32_t>(old >> 59u);
        return (xorshifted >> rot) | (xorshifted << ((32u - rot) & 31u));
    }
    double unit() { return static_cast<double>(next()) / 4294967296.0; }
};

// Tone bins, ascending and odd. Returns false on bad params.
bool toneBins(const n60_measure_multitone_params *p, std::vector<uint32_t> &bins) {
    bins.clear();
    const double df = p->sample_rate / static_cast<double>(p->period_frames);
    const uint32_t half = p->period_frames / 2u;
    const uint32_t g = p->guard_bins;
    const uint32_t minBin = g + 2u;
    const uint32_t maxBin = half - g - 2u;
    const uint32_t spacing = 2u * g + 3u;
    for (uint32_t k = 0;; ++k) {
        const double f = p->low_hz * std::pow(2.0, static_cast<double>(k) / static_cast<double>(p->tones_per_octave));
        if (f > p->high_hz * (1.0 + 1e-12)) break;
        auto bin = static_cast<uint32_t>(std::llround(f / df));
        if ((bin & 1u) == 0u) ++bin;
        if (bin < minBin || bin > maxBin) continue;
        if (!bins.empty() && bin < bins.back() + spacing) continue;
        bins.push_back(bin);
        if (bins.size() >= N60_MEASURE_MULTITONE_MAX_TONES) break;
    }
    return true;
}

// One period with the phases of `seed`, unscaled.
bool synthesise(uint32_t n, const std::vector<uint32_t> &bins, uint64_t seed, std::vector<double> &x) {
    std::vector<Cplx> spectrum(n / 2u + 1u, Cplx{0.0, 0.0});
    Pcg32 rng(seed, 0x6D75746CULL);  // "mutl"
    for (uint32_t b : bins) {
        const double phase = 2.0 * kPi * rng.unit();
        spectrum[b] = Cplx{std::cos(phase), std::sin(phase)};
    }
    return n60::fft::offline::realInverse(spectrum, n, x);
}

void blackmanHarris(uint32_t n, std::vector<double> &w) {
    w.resize(n);
    const double a0 = 0.35875, a1 = 0.48829, a2 = 0.14128, a3 = 0.01168;
    for (uint32_t i = 0; i < n; ++i) {
        const double t = 2.0 * kPi * static_cast<double>(i) / static_cast<double>(n);  // periodic form
        w[i] = a0 - a1 * std::cos(t) + a2 * std::cos(2.0 * t) - a3 * std::cos(3.0 * t);
    }
}

double powerDb(double ratio) { return ratio > 1e-300 ? 10.0 * std::log10(ratio) : -3000.0; }

}  // namespace

extern "C" {

uint32_t n60_measure_multitone_period(double sample_rate) {
    if (!std::isfinite(sample_rate) || sample_rate < 8000.0 || sample_rate > 768000.0) return 0;
    uint32_t n = kPeriodMin;
    while (static_cast<double>(n) < sample_rate && n < kPeriodMax) n <<= 1u;
    return n;
}

void n60_measure_multitone_defaults(double sample_rate, double peak_dbfs, n60_measure_multitone_params *params) {
    if (params == nullptr) return;
    *params = n60_measure_multitone_params{};
    params->struct_size = sizeof(n60_measure_multitone_params);
    params->sample_rate = sample_rate;
    params->period_frames = n60_measure_multitone_period(sample_rate);
    params->low_hz = 20.0;
    params->high_hz = std::isfinite(sample_rate) ? std::min(20000.0, 0.45 * sample_rate) : 20000.0;
    params->tones_per_octave = 3u;
    params->guard_bins = 4u;
    params->peak_dbfs = peak_dbfs;
    params->seed = 1u;
}

int32_t n60_measure_multitone_tones(const n60_measure_multitone_params *params, uint32_t *bins, uint32_t capacity,
                                    uint32_t *count_out) {
    if (count_out != nullptr) *count_out = 0;
    if (!validParams(params) || count_out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    std::vector<uint32_t> tones;
    toneBins(params, tones);
    if (tones.size() < 2u) return N60_MEASURE_ERR_UNUSABLE_EXCITATION;
    if (bins == nullptr || capacity < tones.size()) return N60_MEASURE_ERR_CAPACITY;
    std::copy(tones.begin(), tones.end(), bins);
    *count_out = static_cast<uint32_t>(tones.size());
    return N60_MEASURE_OK;
}

int32_t n60_measure_multitone_generate(const n60_measure_multitone_params *params, float *out, uint64_t capacity,
                                       double *rms_dbfs_out) {
    if (!validParams(params) || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    const uint32_t n = params->period_frames;
    if (capacity < n) return N60_MEASURE_ERR_CAPACITY;
        std::vector<uint32_t> tones;
        toneBins(params, tones);
        if (tones.size() < 2u) return N60_MEASURE_ERR_UNUSABLE_EXCITATION;
        std::vector<double> best;
        std::vector<double> x;
        double bestCrest = HUGE_VAL;
        for (uint32_t c = 0; c < kPhaseCandidates; ++c) {
            const uint64_t seed = static_cast<uint64_t>(params->seed) * kPhaseCandidates + c;
            if (!synthesise(n, tones, seed, x)) return N60_MEASURE_ERR_ALLOC;
            double peak = 0.0, energy = 0.0;
            for (uint32_t i = 0; i < n; ++i) {
                peak = std::max(peak, std::fabs(x[i]));
                energy += x[i] * x[i];
            }
            const double rms = std::sqrt(energy / static_cast<double>(n));
            const double crest = rms > 0.0 ? peak / rms : HUGE_VAL;
            if (crest < bestCrest) {
                bestCrest = crest;
                best.swap(x);
            }
        }
        double peak = 0.0, energy = 0.0;
        for (uint32_t i = 0; i < n; ++i) peak = std::max(peak, std::fabs(best[i]));
        if (!(peak > 0.0)) return N60_MEASURE_ERR_UNUSABLE_EXCITATION;
        const double scale = std::pow(10.0, params->peak_dbfs / 20.0) / peak;
        for (uint32_t i = 0; i < n; ++i) {
            const double v = best[i] * scale;
            out[i] = static_cast<float>(v);
            energy += v * v;
        }
        if (rms_dbfs_out != nullptr) {
            // dBFS RMS re a full-scale sine (RMS 1/sqrt 2), the generator's convention.
            *rms_dbfs_out = 10.0 * std::log10(std::max(energy / static_cast<double>(n), 1e-300) * 2.0);
        }
    return N60_MEASURE_OK;
}

int32_t n60_measure_multitone_analyze(const n60_measure_multitone_params *params, const float *capture, uint64_t count,
                                      uint64_t start_frame, uint32_t periods, double *frequency_hz, double *tone_db,
                                      double *dn_db, uint32_t capacity, n60_measure_multitone_info *info_out) {
    if (info_out != nullptr) *info_out = n60_measure_multitone_info{};
    if (!validParams(params) || capture == nullptr || periods == 0u) return N60_MEASURE_ERR_ARGUMENT;
    if (frequency_hz == nullptr || tone_db == nullptr || dn_db == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    const uint32_t n = params->period_frames;
    if (start_frame > count || (count - start_frame) / n < periods) return N60_MEASURE_ERR_SIZE;
        std::vector<uint32_t> tones;
        toneBins(params, tones);
        if (tones.size() < 2u) return N60_MEASURE_ERR_UNUSABLE_EXCITATION;
        const uint32_t gaps = static_cast<uint32_t>(tones.size()) - 1u;
        if (capacity < gaps) return N60_MEASURE_ERR_CAPACITY;

        std::vector<double> window;
        blackmanHarris(n, window);
        double windowEnergy = 0.0;
        for (double w : window) windowEnergy += w * w;

        n60::fft::offline::RealPlan plan;
        if (!n60::fft::offline::realPlanInit(plan, n)) return N60_MEASURE_ERR_ALLOC;
        std::vector<double> frame(n);
        std::vector<Cplx> spectrum(n / 2u + 1u);
        std::vector<double> power(n / 2u + 1u, 0.0);
        for (uint32_t p = 0; p < periods; ++p) {
            const float *src = capture + start_frame + static_cast<uint64_t>(p) * n;
            for (uint32_t i = 0; i < n; ++i) frame[i] = static_cast<double>(src[i]) * window[i];
            if (!n60::fft::offline::realForwardPlanned(plan, frame.data(), spectrum.data())) return N60_MEASURE_ERR_ALLOC;
            for (size_t k = 0; k < power.size(); ++k) power[k] += spectrum[k].re * spectrum[k].re + spectrum[k].im * spectrum[k].im;
        }
        const double fullScaleSine = static_cast<double>(n) * windowEnergy / 4.0 * static_cast<double>(periods);
        const uint32_t g = params->guard_bins;
        const double df = params->sample_rate / static_cast<double>(n);

        std::vector<double> tonePower(tones.size(), 0.0);
        for (size_t t = 0; t < tones.size(); ++t) {
            double sum = 0.0;
            for (uint32_t k = tones[t] - g; k <= tones[t] + g; ++k) sum += power[k];
            tonePower[t] = sum;
        }
        double allTones = 0.0, allGaps = 0.0;
        for (double v : tonePower) allTones += v;
        for (uint32_t i = 0; i < gaps; ++i) {
            double gap = 0.0;
            for (uint32_t k = tones[i] + g + 1u; k < tones[i + 1u] - g; ++k) gap += power[k];
            allGaps += gap;
            const double meanTone = 0.5 * (tonePower[i] + tonePower[i + 1u]);
            frequency_hz[i] = df * std::sqrt(static_cast<double>(tones[i]) * static_cast<double>(tones[i + 1u]));
            tone_db[i] = powerDb(meanTone / fullScaleSine);
            dn_db[i] = powerDb(meanTone > 0.0 ? gap / meanTone : 0.0);
        }
        if (info_out != nullptr) {
            info_out->tone_count = static_cast<uint32_t>(tones.size());
            info_out->gap_count = gaps;
            info_out->periods_used = periods;
            const double ratio = allTones > 0.0 ? allGaps / allTones : 0.0;
            info_out->total_dn_db = powerDb(ratio);
            info_out->total_dn_percent = 100.0 * std::sqrt(ratio);
        }
    return N60_MEASURE_OK;
}

}  // extern "C"
