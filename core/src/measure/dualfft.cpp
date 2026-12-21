// E38 I16 S37: offline dual-channel FFT estimator for measuring with music or noise (design note I16 in
// docs/epics/E38.md). H1 = sum conj(X) Y / sum |X|^2 over Hann frames with 50 % overlap (Welch 1967), coherence
// g2 = |sum conj(X) Y|^2 / (sum |X|^2 sum |Y|^2) (Bendat and Piersol, Random Data, 4th ed., 2010, ch. 6 and 9).
// Control or worker thread only; allocates; deterministic (fixed summation order, no threads, no randomness).
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <new>
#include <vector>

#include "offline_fft.hpp"
#include "n60/measure.h"

namespace {

using n60::fft::offline::Cplx;
using n60::fft::offline::RealPlan;

constexpr double kPi = 3.14159265358979323846;

bool validRate(double r) { return std::isfinite(r) && r >= 8000.0 && r <= 768000.0; }

bool validParams(const n60_measure_dualfft_params *p) {
    if (p == nullptr || !validRate(p->sample_rate)) return false;
    auto pos = [](double v) { return std::isfinite(v) && v > 0.0; };
    return pos(p->frame_seconds) && p->frame_seconds <= 2.0 && pos(p->max_delay_seconds) && p->max_delay_seconds <= 2.0 &&
           std::isfinite(p->lead_seconds) && p->lead_seconds >= 0.0 && pos(p->drift_limit_ppm) && pos(p->dynamic_range_db) &&
           pos(p->coherence_min) && p->coherence_min <= 1.0 && std::isfinite(p->snr_db) && pos(p->smoothing_octaves) &&
           p->smoothing_octaves <= 2.0 && pos(p->noise_band_low_hz) && pos(p->noise_band_high_hz) &&
           p->noise_band_high_hz > p->noise_band_low_hz && pos(p->too_noisy_fraction) && std::isfinite(p->noise_burst_db) &&
           pos(p->noise_burst_seconds);
}

// Mean of `in` over [k 2^-w, k 2^w] bins (w = octaves / 2), by prefix sums; bin 0 is 0.
std::vector<double> smoothMean(const std::vector<double> &in, double octaves) {
    const size_t bins = in.size();
    std::vector<double> prefix(bins + 1, 0.0), out(bins, 0.0);
    for (size_t k = 0; k < bins; ++k) prefix[k + 1] = prefix[k] + in[k];
    const double w = std::pow(2.0, octaves / 2.0);
    for (size_t k = 1; k < bins; ++k) {
        const size_t lo = std::max<size_t>(1, static_cast<size_t>(std::floor(static_cast<double>(k) / w)));
        const size_t hi = std::min(bins - 1, std::max(k, static_cast<size_t>(std::ceil(static_cast<double>(k) * w))));
        out[k] = (prefix[hi + 1] - prefix[lo]) / static_cast<double>(hi - lo + 1);
    }
    return out;
}

struct Band {
    double centre;
    size_t lo, hi;  // bins, inclusive
};

}  // namespace

struct n60_measure_dualfft_result {
    n60_measure_dualfft_info info{};
    double sampleRate = 0.0;
    std::vector<Cplx> h;
    std::vector<double> coherence;
    std::vector<uint8_t> confident;
    std::vector<float> ir;
};

extern "C" {

void n60_measure_dualfft_defaults(double sample_rate, n60_measure_dualfft_params *p) {
    if (p == nullptr) return;
    p->struct_size = sizeof(n60_measure_dualfft_params);
    p->sample_rate = sample_rate;
    p->frame_seconds = 0.5;
    p->max_delay_seconds = 0.3;
    p->lead_seconds = 0.001;
    p->drift_limit_ppm = 2.0;
    p->dynamic_range_db = 40.0;
    p->coherence_min = 0.8;
    p->snr_db = 10.0;
    p->smoothing_octaves = 1.0 / 6.0;
    p->noise_band_low_hz = 50.0;
    p->noise_band_high_hz = 10000.0;
    p->too_noisy_fraction = 1.0 / 3.0;
    p->noise_burst_db = 10.0;
    p->noise_burst_seconds = 2.0;
}

uint32_t n60_measure_dualfft_frame_size(double sample_rate, double frame_seconds) {
    if (!validRate(sample_rate) || !(std::isfinite(frame_seconds) && frame_seconds > 0.0 && frame_seconds <= 2.0)) return 0;
    const double want = sample_rate * frame_seconds;
    uint64_t n = 256;
    while (static_cast<double>(n) < want && n < (1ull << 22)) n <<= 1;
    return static_cast<uint32_t>(n);
}

int32_t n60_measure_dualfft_analyse(const n60_measure_dualfft_params *params, const float *reference,
                                    uint64_t reference_count, const float *capture, uint64_t capture_count,
                                    uint64_t preroll_frames, double known_delay_samples,
                                    n60_measure_dualfft_result **out) {
    if (out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    *out = nullptr;
    if (!validParams(params) || reference == nullptr || capture == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (preroll_frames > capture_count) return N60_MEASURE_ERR_ARGUMENT;
    const double fs = params->sample_rate;
    const uint32_t N = n60_measure_dualfft_frame_size(fs, params->frame_seconds);
    if (N == 0) return N60_MEASURE_ERR_ARGUMENT;
    const uint64_t hop = N / 2;
    const uint64_t bins = N / 2 + 1;
    if (reference_count < 4ull * N) return N60_MEASURE_ERR_SIZE;
    if (preroll_frames != 0 && preroll_frames < N) return N60_MEASURE_ERR_SIZE;

    {   // vectors only: with exceptions off, an allocation failure ends the process as in the other measure maths
        const float *take = capture + preroll_frames;
        const int64_t takeCount = static_cast<int64_t>(capture_count - preroll_frames);
        const int64_t refCount = static_cast<int64_t>(reference_count);

        // ---- bulk delay and drift ----------------------------------------------------------------------------------
        const int64_t segLen = std::min<int64_t>(static_cast<int64_t>(5.0 * fs), refCount / 4);
        const int64_t window = static_cast<int64_t>(0.02 * fs);
        auto findAt = [&](int64_t start, int64_t lagLo, int64_t lagHi, n60_measure_loopback_delay *d) {
            lagLo = std::max<int64_t>(0, lagLo);
            lagHi = std::min<int64_t>(lagHi, takeCount - start - segLen);
            if (lagHi < lagLo) return false;
            return n60_measure_loopback_find_delay(reference, reference_count, static_cast<uint64_t>(start),
                                                   static_cast<uint64_t>(segLen), take, static_cast<uint64_t>(takeCount),
                                                   static_cast<uint64_t>(lagLo), static_cast<uint64_t>(lagHi), fs, d) != 0;
        };
        n60_measure_loopback_delay first{};
        double delay = 0.0;
        if (known_delay_samples >= 0.0 && std::isfinite(known_delay_samples)) {
            const int64_t k = static_cast<int64_t>(std::llround(known_delay_samples));
            delay = known_delay_samples;
            if (findAt(0, k - window, k + window, &first)) delay = first.samples;
        } else {
            if (!findAt(0, 0, static_cast<int64_t>(params->max_delay_seconds * fs), &first)) return N60_MEASURE_ERR_NO_DELAY;
            delay = first.samples;
        }
        double slope = 0.0;  // d(delay) / d(reference time), the capture clock over the reference clock minus 1
        double driftPpm = 0.0;
        uint32_t corrected = 0;
        const double centreFirst = static_cast<double>(segLen) / 2.0;
        const int64_t lead = static_cast<int64_t>(std::llround(params->lead_seconds * fs));
        const int64_t removed = std::max<int64_t>(0, static_cast<int64_t>(std::floor(delay)) - lead);

        // The capture aligned to the reference time r: the integer delay taken off, and with drift a Lagrange-4 read at
        // r (1 + slope) + removed - slope c1 (so the delay at the first segment's centre is unchanged).
        auto takeAt = [&](int64_t r) -> double {
            if (slope == 0.0) {
                const int64_t k = r + removed;
                return (k >= 0 && k < takeCount) ? static_cast<double>(take[k]) : 0.0;
            }
            const double pos = static_cast<double>(r) * (1.0 + slope) + static_cast<double>(removed) - slope * centreFirst;
            const int64_t j = static_cast<int64_t>(std::floor(pos));
            return static_cast<double>(
                n60_measure_lagrange4(take, static_cast<uint64_t>(takeCount), 0, j, static_cast<float>(pos - static_cast<double>(j))));
        };

        if (refCount >= static_cast<int64_t>(8.0 * fs)) {
            n60_measure_loopback_delay last{};
            const int64_t lastStart = refCount - segLen;
            const int64_t d0 = static_cast<int64_t>(std::llround(delay));
            if (findAt(lastStart, d0 - window, d0 + window, &last)) {
                const double centreLast = static_cast<double>(lastStart) + static_cast<double>(segLen) / 2.0;
                slope = (last.samples - delay) / (centreLast - centreFirst);
                driftPpm = slope * 1e6;
                if (std::fabs(driftPpm) > params->drift_limit_ppm) {
                    corrected = 1;
                    // A drifting segment smears its correlation peak, so refine: align both segments with the slope so
                    // far, measure the small residual delays and fold their difference into the slope.
                    const int64_t pad = static_cast<int64_t>(0.01 * fs);
                    std::vector<float> aligned(static_cast<size_t>(segLen + pad));
                    double resFirst = delay - static_cast<double>(removed);
                    for (int pass = 0; pass < 3; ++pass) {
                        double res[2] = {0.0, 0.0};
                        bool ok = true;
                        for (int w = 0; w < 2 && ok; ++w) {
                            const int64_t start = w == 0 ? 0 : lastStart;
                            for (int64_t i = 0; i < segLen + pad; ++i) aligned[static_cast<size_t>(i)] = static_cast<float>(takeAt(start + i));
                            n60_measure_loopback_delay d{};
                            ok = n60_measure_loopback_find_delay(reference + start, static_cast<uint64_t>(segLen), 0,
                                                                 static_cast<uint64_t>(segLen), aligned.data(), aligned.size(), 0,
                                                                 static_cast<uint64_t>(pad), fs, &d) != 0;
                            res[w] = d.samples;
                        }
                        if (!ok) break;
                        resFirst = res[0];
                        const double correction = (res[1] - res[0]) / (centreLast - centreFirst);
                        slope += correction;
                        if (std::fabs(correction) < 1e-9) break;
                    }
                    driftPpm = slope * 1e6;
                    delay = static_cast<double>(removed) + resFirst;
                }
            }
        }
        if (!corrected) slope = 0.0;

        // ---- frames ------------------------------------------------------------------------------------------------
        std::vector<double> win(N);
        for (uint32_t n = 0; n < N; ++n) win[n] = 0.5 * (1.0 - std::cos(2.0 * kPi * static_cast<double>(n) / N));
        RealPlan plan;
        if (!n60::fft::offline::realPlanInit(plan, N)) return N60_MEASURE_ERR_SIZE;
        std::vector<double> xb(N), yb(N);
        std::vector<Cplx> xs(bins), ys(bins);
        const uint64_t frameCount = (static_cast<uint64_t>(refCount) - N) / hop + 1;
        auto loadFrame = [&](uint64_t f) {
            const int64_t r0 = static_cast<int64_t>(f * hop);
            for (uint32_t n = 0; n < N; ++n) {
                xb[n] = win[n] * static_cast<double>(reference[r0 + n]);
                yb[n] = win[n] * takeAt(r0 + n);
            }
            n60::fft::offline::realForwardPlanned(plan, xb.data(), xs.data());
            n60::fft::offline::realForwardPlanned(plan, yb.data(), ys.data());
        };

        std::vector<double> sxx(bins, 0.0), syy(bins, 0.0);
        std::vector<Cplx> sxy(bins, Cplx{0.0, 0.0});
        for (uint64_t f = 0; f < frameCount; ++f) {
            loadFrame(f);
            for (uint64_t k = 0; k < bins; ++k) {
                sxx[k] += xs[k].re * xs[k].re + xs[k].im * xs[k].im;
                syy[k] += ys[k].re * ys[k].re + ys[k].im * ys[k].im;
                sxy[k].re += xs[k].re * ys[k].re + xs[k].im * ys[k].im;   // conj(X) Y
                sxy[k].im += xs[k].re * ys[k].im - xs[k].im * ys[k].re;
            }
        }
        const double invF = 1.0 / static_cast<double>(frameCount);
        for (uint64_t k = 0; k < bins; ++k) {
            sxx[k] *= invF;
            syy[k] *= invF;
            sxy[k].re *= invF;
            sxy[k].im *= invF;
        }

        // ---- noise spectrum from the pre-roll ------------------------------------------------------------------------
        std::vector<double> snn(bins, 0.0);
        uint32_t noiseFrames = 0;
        if (preroll_frames >= N) {
            const uint64_t nf = (preroll_frames - N) / hop + 1;
            for (uint64_t f = 0; f < nf; ++f) {
                for (uint32_t n = 0; n < N; ++n) yb[n] = win[n] * static_cast<double>(capture[f * hop + n]);
                n60::fft::offline::realForwardPlanned(plan, yb.data(), ys.data());
                for (uint64_t k = 0; k < bins; ++k) snn[k] += ys[k].re * ys[k].re + ys[k].im * ys[k].im;
            }
            for (auto &v : snn) v /= static_cast<double>(nf);
            noiseFrames = static_cast<uint32_t>(nf);
        }

        // ---- H1, coherence, smoothed criteria ------------------------------------------------------------------------
        double maxSxx = 0.0, maxSyy = 0.0;
        for (uint64_t k = 1; k < bins; ++k) {
            maxSxx = std::max(maxSxx, sxx[k]);
            maxSyy = std::max(maxSyy, syy[k]);
        }
        if (!(maxSxx > 0.0)) return N60_MEASURE_ERR_ARGUMENT;
        std::vector<Cplx> h(bins, Cplx{0.0, 0.0});
        std::vector<double> coh(bins, 0.0), hPow(bins, 0.0);
        for (uint64_t k = 1; k < bins; ++k) {
            if (sxx[k] <= 1e-14 * maxSxx) continue;
            h[k].re = sxy[k].re / sxx[k];
            h[k].im = sxy[k].im / sxx[k];
            const double cross = sxy[k].re * sxy[k].re + sxy[k].im * sxy[k].im;
            coh[k] = syy[k] > 0.0 ? std::min(1.0, cross / (sxx[k] * syy[k])) : 0.0;
            hPow[k] = (h[k].re * h[k].re + h[k].im * h[k].im) * sxx[k];
        }
        const std::vector<double> sxxSm = smoothMean(sxx, params->smoothing_octaves);
        const std::vector<double> cohSm = smoothMean(coh, params->smoothing_octaves);
        const std::vector<double> sigSm = smoothMean(hPow, params->smoothing_octaves);
        std::vector<double> snnFloored(bins);
        for (uint64_t k = 0; k < bins; ++k) snnFloored[k] = std::max(snn[k], 1e-14 * maxSyy);
        const std::vector<double> nzSm = smoothMean(snnFloored, params->smoothing_octaves);
        // The excitation test is on constant-Q band power (the smoothed power per bin times the bin number), so pink noise
        // is flat and a programme's bass does not make its treble look absent.
        double maxSxxSm = 0.0;
        for (uint64_t k = 1; k < bins; ++k) maxSxxSm = std::max(maxSxxSm, sxxSm[k] * static_cast<double>(k));

        const double rangeLin = std::pow(10.0, -params->dynamic_range_db / 10.0);
        const double snrLin = std::pow(10.0, params->snr_db / 10.0);
        std::vector<uint8_t> inRange(bins, 0), conf(bins, 0);
        for (uint64_t k = 1; k < bins; ++k) {
            inRange[k] = sxxSm[k] * static_cast<double>(k) >= rangeLin * maxSxxSm ? 1 : 0;
            const bool okCoh = cohSm[k] >= params->coherence_min;
            const bool okSnr = noiseFrames == 0 || sigSm[k] >= snrLin * nzSm[k];
            conf[k] = (inRange[k] && okCoh && okSnr) ? 1 : 0;
        }

        // ---- 1/3-octave bands: noise verdicts ------------------------------------------------------------------------
        std::vector<Band> bands;
        {
            const double edge = std::pow(2.0, 1.0 / 6.0);
            for (int i = -20; i <= 20; ++i) {
                const double c = 1000.0 * std::pow(2.0, static_cast<double>(i) / 3.0);
                if (c < params->noise_band_low_hz * 0.99 || c > params->noise_band_high_hz * 1.01) continue;
                const double binHz = fs / N;
                const size_t lo = std::max<size_t>(1, static_cast<size_t>(std::ceil(c / edge / binHz)));
                const size_t hi = std::min<size_t>(bins - 1, static_cast<size_t>(std::floor(c * edge / binHz)));
                if (hi >= lo) bands.push_back({c, lo, hi});
            }
        }
        uint32_t validBands = 0, noisyBands = 0;
        std::vector<uint8_t> bandValid(bands.size(), 0);
        for (size_t b = 0; b < bands.size(); ++b) {
            double ex = 0.0, sy = 0.0, nz = 0.0;
            for (size_t k = bands[b].lo; k <= bands[b].hi; ++k) {
                ex += sxx[k];
                sy += syy[k];
                nz += snnFloored[k];
            }
            const double n = static_cast<double>(bands[b].hi - bands[b].lo + 1);
            if (ex / n * (bands[b].centre / (fs / N)) < rangeLin * maxSxxSm) continue;
            bandValid[b] = 1;
            ++validBands;
            if (noiseFrames > 0 && sy < (1.0 + snrLin) * nz) ++noisyBands;
        }
        uint32_t verdict = 0;
        if (noiseFrames > 0 && validBands > 0 &&
            static_cast<double>(noisyBands) > params->too_noisy_fraction * static_cast<double>(validBands)) {
            verdict |= N60_DUALFFT_VERDICT_TOO_NOISY;
        }

        // ---- noise during the take: the incoherent output power per frame and band ----------------------------------
        uint32_t burstBands = 0;
        double burstSeconds = 0.0;
        if (noiseFrames > 0 && !bands.empty()) {
            std::vector<double> resid(bands.size() * frameCount, 0.0);
            for (uint64_t f = 0; f < frameCount; ++f) {
                loadFrame(f);
                for (size_t b = 0; b < bands.size(); ++b) {
                    double e = 0.0;
                    for (size_t k = bands[b].lo; k <= bands[b].hi; ++k) {
                        const double rr = ys[k].re - (h[k].re * xs[k].re - h[k].im * xs[k].im);
                        const double ri = ys[k].im - (h[k].re * xs[k].im + h[k].im * xs[k].re);
                        e += rr * rr + ri * ri;
                    }
                    resid[b * frameCount + f] = e;
                }
            }
            const double burstLin = std::pow(10.0, params->noise_burst_db / 10.0);
            const double hopSeconds = static_cast<double>(hop) / fs;
            for (size_t b = 0; b < bands.size(); ++b) {
                if (!bandValid[b]) continue;
                double nz = 0.0;
                for (size_t k = bands[b].lo; k <= bands[b].hi; ++k) nz += snnFloored[k];
                std::vector<double> sorted(resid.begin() + static_cast<std::ptrdiff_t>(b * frameCount),
                                           resid.begin() + static_cast<std::ptrdiff_t>((b + 1) * frameCount));
                std::sort(sorted.begin(), sorted.end());
                const double median = sorted[sorted.size() / 2];
                const double limit = burstLin * std::max(nz, median);
                uint64_t flagged = 0;
                for (uint64_t f = 0; f < frameCount; ++f) flagged += resid[b * frameCount + f] >= limit ? 1 : 0;
                const double seconds = static_cast<double>(flagged) * hopSeconds;
                if (seconds > params->noise_burst_seconds) {
                    ++burstBands;
                    burstSeconds = std::max(burstSeconds, seconds);
                    for (size_t k = bands[b].lo; k <= bands[b].hi; ++k) conf[k] = 0;
                }
            }
            if (burstBands > 0) verdict |= N60_DUALFFT_VERDICT_NOISE_DURING;
        }

        // ---- result --------------------------------------------------------------------------------------------------
        auto *res = new (std::nothrow) n60_measure_dualfft_result();
        if (res == nullptr) return N60_MEASURE_ERR_ALLOC;
        res->sampleRate = fs;
        for (uint64_t k = 1; k < bins; ++k) {
            if (!inRange[k]) h[k] = Cplx{0.0, 0.0};
        }
        std::vector<double> irD;
        if (!n60::fft::offline::realInverse(h, N, irD)) {
            delete res;
            return N60_MEASURE_ERR_SIZE;
        }
        res->ir.resize(N);
        for (uint32_t n = 0; n < N; ++n) res->ir[n] = static_cast<float>(irD[n]);
        res->h = std::move(h);
        res->coherence = std::move(cohSm);
        res->confident = std::move(conf);

        n60_measure_dualfft_info &info = res->info;
        info.struct_size = sizeof(info);
        info.frame_size = N;
        info.bins = static_cast<uint32_t>(bins);
        info.frames_used = static_cast<uint32_t>(frameCount);
        info.noise_frames = noiseFrames;
        info.delay_samples = delay;
        info.removed_samples = removed;
        info.drift_ppm = driftPpm;
        info.drift_corrected = corrected;
        info.verdict = verdict;
        info.valid_bands = validBands;
        info.noisy_bands = noisyBands;
        info.burst_bands = burstBands;
        info.burst_seconds = burstSeconds;

        // Confident ranges: runs of confident bins, dropping runs narrower than 1/12 octave; keep the widest 32.
        struct Run { double lo, hi; };
        std::vector<Run> runs;
        const double binHz = fs / N;
        uint64_t k = 1;
        while (k < bins) {
            if (!res->confident[k]) { ++k; continue; }
            uint64_t e = k;
            while (e + 1 < bins && res->confident[e + 1]) ++e;
            const double lo = (static_cast<double>(k) - 0.5) * binHz, hi = (static_cast<double>(e) + 0.5) * binHz;
            if (hi / lo >= std::pow(2.0, 1.0 / 12.0)) runs.push_back({lo, hi});
            k = e + 1;
        }
        if (runs.size() > N60_DUALFFT_MAX_RANGES) {
            std::stable_sort(runs.begin(), runs.end(), [](const Run &a, const Run &b) { return b.hi / b.lo < a.hi / a.lo; });
            runs.resize(N60_DUALFFT_MAX_RANGES);
            std::sort(runs.begin(), runs.end(), [](const Run &a, const Run &b) { return a.lo < b.lo; });
        }
        info.range_count = static_cast<uint32_t>(runs.size());
        for (size_t i = 0; i < runs.size(); ++i) info.ranges[i] = {runs[i].lo, runs[i].hi};

        *out = res;
        return (verdict & N60_DUALFFT_VERDICT_TOO_NOISY) ? N60_MEASURE_ERR_TOO_NOISY : N60_MEASURE_OK;
    }
}

void n60_measure_dualfft_destroy(n60_measure_dualfft_result *result) { delete result; }

int32_t n60_measure_dualfft_info_get(const n60_measure_dualfft_result *result, n60_measure_dualfft_info *info) {
    if (result == nullptr || info == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    *info = result->info;
    return N60_MEASURE_OK;
}

int32_t n60_measure_dualfft_ir(const n60_measure_dualfft_result *result, float *out, uint64_t capacity) {
    if (result == nullptr || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (capacity < result->ir.size()) return N60_MEASURE_ERR_CAPACITY;
    std::memcpy(out, result->ir.data(), result->ir.size() * sizeof(float));
    return N60_MEASURE_OK;
}

int32_t n60_measure_dualfft_response(const n60_measure_dualfft_result *result, double *frequency_hz, double *magnitude_db,
                                     double *phase_rad, double *coherence, uint8_t *confident, uint64_t capacity) {
    if (result == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    const uint64_t bins = result->h.size();
    if (capacity < bins) return N60_MEASURE_ERR_CAPACITY;
    const double binHz = result->sampleRate / result->info.frame_size;
    for (uint64_t k = 0; k < bins; ++k) {
        const Cplx &v = result->h[k];
        if (frequency_hz != nullptr) frequency_hz[k] = static_cast<double>(k) * binHz;
        if (magnitude_db != nullptr) {
            const double m = std::sqrt(v.re * v.re + v.im * v.im);
            magnitude_db[k] = m > 1e-12 ? 20.0 * std::log10(m) : -240.0;
        }
        if (phase_rad != nullptr) phase_rad[k] = std::atan2(v.im, v.re);
        if (coherence != nullptr) coherence[k] = result->coherence[k];
        if (confident != nullptr) confident[k] = result->confident[k];
    }
    return N60_MEASURE_OK;
}

double n60_measure_dualfft_coverage(const n60_measure_dualfft_result *result, double low_hz, double high_hz) {
    if (result == nullptr || !(std::isfinite(low_hz) && std::isfinite(high_hz) && low_hz > 0.0 && high_hz > low_hz)) return 0.0;
    const double binHz = result->sampleRate / result->info.frame_size;
    const size_t bins = result->confident.size();
    const int points = std::max(2, static_cast<int>(std::ceil(std::log2(high_hz / low_hz) * 24.0)) + 1);
    int covered = 0;
    for (int i = 0; i < points; ++i) {
        const double f = low_hz * std::pow(high_hz / low_hz, static_cast<double>(i) / (points - 1));
        const size_t k = static_cast<size_t>(std::llround(f / binHz));
        if (k >= 1 && k < bins && result->confident[k]) ++covered;
    }
    return static_cast<double>(covered) / points;
}

double n60_measure_range_coverage(const n60_measure_dualfft_range *ranges, uint32_t count, double low_hz, double high_hz) {
    if (!(std::isfinite(low_hz) && std::isfinite(high_hz) && low_hz > 0.0 && high_hz > low_hz)) return 0.0;
    if (ranges == nullptr && count > 0) return 0.0;
    const int points = std::max(2, static_cast<int>(std::ceil(std::log2(high_hz / low_hz) * 24.0)) + 1);
    int covered = 0;
    for (int i = 0; i < points; ++i) {
        const double f = low_hz * std::pow(high_hz / low_hz, static_cast<double>(i) / (points - 1));
        for (uint32_t r = 0; r < count; ++r) {
            if (f >= ranges[r].low_hz && f <= ranges[r].high_hz) { ++covered; break; }
        }
    }
    return static_cast<double>(covered) / points;
}

int32_t n60_measure_range_gaps(const n60_measure_dualfft_range *ranges, uint32_t count, double low_hz, double high_hz,
                               n60_measure_dualfft_range *out, uint32_t capacity) {
    if (!(std::isfinite(low_hz) && std::isfinite(high_hz) && low_hz > 0.0 && high_hz > low_hz)) return N60_MEASURE_ERR_ARGUMENT;
    if ((ranges == nullptr && count > 0) || (out == nullptr && capacity > 0)) return N60_MEASURE_ERR_ARGUMENT;
    std::vector<n60_measure_dualfft_range> sorted(ranges, ranges + count);
    std::stable_sort(sorted.begin(), sorted.end(),
                     [](const n60_measure_dualfft_range &a, const n60_measure_dualfft_range &b) { return a.low_hz < b.low_hz; });
    uint32_t found = 0;
    auto emit = [&](double lo, double hi) {
        if (found < capacity) out[found] = {lo, hi};
        ++found;
    };
    double cursor = low_hz;
    for (const auto &range : sorted) {
        if (range.low_hz > cursor) emit(cursor, std::min(range.low_hz, high_hz));
        cursor = std::max(cursor, range.high_hz);
        if (cursor >= high_hz) break;
    }
    if (cursor < high_hz) emit(cursor, high_hz);
    return static_cast<int32_t>(found);
}

}  // extern "C"
