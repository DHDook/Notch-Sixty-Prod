// E17 S3: export domain (n60/export.h). Wraps the PEQ stage's own section design so exported coefficients are the live ones.
// E21 S15 part 3a (G97): the impulse-set maths of the export renderer moved here from the shell (owner rule, 9 Dec 2026).
// Offline only: never called from an audio callback; deterministic, never throws across the C boundary.
#include "n60/export.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "measure/offline_fft.hpp"
#include "n60/graph.h"

namespace {

constexpr double kPi = 3.14159265358979323846;

// Callers pass n at most 2^62 (spans are clamped first), so the doubling never wraps.
uint64_t nextPowerOfTwo(uint64_t n) {
    uint64_t p = 1;
    while (p < n) p <<= 1;
    return p;
}

// Longest span a length plan looks at: anything longer is cut to the maximum either way.
constexpr uint64_t kSpanCap = static_cast<uint64_t>(N60_EXPORT_IMPULSE_MAX_FRAMES) * 4u;

}  // namespace

extern "C" uint32_t n60_export_abi_version(void) { return N60_EXPORT_ABI_VERSION; }

extern "C" int32_t n60_export_peq_biquad(uint32_t type, double sampleRate, double hz, double gainDb, double q, double *coefficients5) {
    if (coefficients5 == nullptr) return 0;
    return n60_eq_design_section(type, sampleRate, hz, gainDb, q, coefficients5);
}

extern "C" float n60_export_peak(const float *x, uint64_t count) {
    if (x == nullptr) return 0.0f;
    float peak = 0.0f;
    for (uint64_t i = 0; i < count; ++i) peak = std::max(peak, std::fabs(x[i]));
    return peak;
}

extern "C" int32_t n60_export_render_finished(uint64_t rendered, uint64_t horizon, uint64_t block, uint64_t longest,
                                              float path_peak, float block_peak, float global_peak) {
    if (rendered < horizon) return 0;
    if (path_peak == 0.0f) return rendered >= std::max<uint64_t>(longest, N60_EXPORT_IMPULSE_MIN_FRAMES) ? 1 : 0;
    const float reference = std::max(path_peak, global_peak);
    return (block_peak <= reference * N60_EXPORT_TAIL_FRACTION && rendered / 2 >= block) ? 1 : 0;
}

extern "C" int32_t n60_export_path_extent_of(const float *h, uint64_t count, float global_peak, n60_export_path_extent *out) {
    if (out == nullptr || (h == nullptr && count != 0)) return 0;
    *out = n60_export_path_extent{};
    const float tail = global_peak * N60_EXPORT_TAIL_FRACTION;
    const float lead = global_peak * N60_EXPORT_LEAD_FRACTION;
    if (n60_export_peak(h, count) <= tail) {
        out->silent = 1;
        return 1;
    }
    for (uint64_t i = 0; i < count; ++i) {
        if (std::fabs(h[i]) > lead) {
            out->hasLead = 1;
            out->lead = i;
            break;
        }
    }
    for (uint64_t i = count; i > 0; --i) {
        if (std::fabs(h[i - 1]) > tail) {
            out->end = i;
            break;
        }
    }
    return 1;
}

extern "C" int32_t n60_export_set_extent_add(n60_export_set_extent *set, const float *h, uint64_t count, float global_peak,
                                             n60_export_path_extent *path) {
    if (set == nullptr) return 0;
    n60_export_path_extent local{};
    if (n60_export_path_extent_of(h, count, global_peak, &local) != 1) return 0;
    if (path != nullptr) *path = local;
    if (local.silent != 0) return 1;
    set->audiblePaths += 1;
    if (local.hasLead != 0 && (set->hasLead == 0 || local.lead < set->lead)) {
        set->hasLead = 1;
        set->lead = local.lead;
    }
    set->end = std::max(set->end, local.end);
    return 1;
}

extern "C" int32_t n60_export_plan_length(uint64_t lead, uint64_t end, int32_t has_fixed, int64_t fixed_frames,
                                          n60_export_length *out) {
    if (out == nullptr) return 0;
    const uint64_t span = end > lead ? std::min(end - lead, kSpanCap) : 1;
    const uint64_t needed = std::max<uint64_t>(N60_EXPORT_IMPULSE_MIN_FRAMES, nextPowerOfTwo(span));
    *out = n60_export_length{};
    out->needed = needed;
    out->frames = std::min<uint64_t>(needed, N60_EXPORT_IMPULSE_MAX_FRAMES);
    if (has_fixed != 0) {
        const int64_t clamped = std::max<int64_t>(N60_EXPORT_IMPULSE_MIN_FIXED_FRAMES,
                                                  std::min<int64_t>(fixed_frames, N60_EXPORT_IMPULSE_MAX_FRAMES));
        out->frames = static_cast<uint64_t>(clamped);
        if (out->frames < needed) {
            out->fade = 1;
            out->reason = 1;
        }
    } else if (needed > N60_EXPORT_IMPULSE_MAX_FRAMES) {
        out->fade = 1;
        out->reason = 2;
    }
    return 1;
}

extern "C" int32_t n60_export_trim_path(const float *source, uint64_t source_count, uint64_t lead, uint32_t fade, float *out,
                                        uint64_t frames) {
    if (out == nullptr || (source == nullptr && source_count != 0)) return 0;
    const uint64_t available = source_count > lead ? std::min(frames, source_count - lead) : 0;
    for (uint64_t i = 0; i < available; ++i) out[i] = source[lead + i];
    for (uint64_t i = available; i < frames; ++i) out[i] = 0.0f;
    if (fade != 0) {
        // Half-Hann over the last n frames: the k-th from the start of the fade is scaled by (1 + cos(pi (k + 1) / n)) / 2,
        // so the last sample is exactly zero.
        const uint64_t n = std::max<uint64_t>(8, frames / 100);
        if (frames > n) {
            const uint64_t start = frames - n;
            for (uint64_t k = 0; k < n; ++k) {
                const double w = 0.5 * (1.0 + std::cos(kPi * static_cast<double>(k + 1) / static_cast<double>(n)));
                out[start + k] *= static_cast<float>(w);
            }
        }
    }
    return 1;
}

extern "C" int32_t n60_export_headroom_begin(double sample_rate, uint64_t frames, n60_export_headroom_scan *scan) {
    // The rate bound keeps every bin cast below in range (a tiny rate would overflow uint64_t).
    if (scan == nullptr || !(sample_rate >= N60_EXPORT_HEADROOM_MIN_RATE) ||
        !(sample_rate <= N60_EXPORT_HEADROOM_MAX_RATE) || frames == 0 ||
        frames > N60_EXPORT_IMPULSE_MAX_FRAMES) {
        return 0;
    }
    *scan = n60_export_headroom_scan{};
    scan->sampleRate = sample_rate;
    scan->frames = frames;
    scan->size = std::max<uint64_t>(4, nextPowerOfTwo(frames));
    const double n = static_cast<double>(scan->size);
    const double top = std::min(20000.0, 0.45 * sample_rate);
    scan->lowBin = std::max<uint64_t>(1, static_cast<uint64_t>(std::ceil(20.0 * n / sample_rate)));
    scan->highBin = std::min<uint64_t>(scan->size / 2, static_cast<uint64_t>(std::floor(top * n / sample_rate)));
    scan->bestBin = scan->lowBin;
    return 1;
}

extern "C" int32_t n60_export_headroom_add(n60_export_headroom_scan *scan, const float *h, uint64_t count) {
    if (scan == nullptr || scan->size == 0 || (h == nullptr && count != 0)) return 0;
    std::vector<double> x(scan->size, 0.0);
    const uint64_t used = std::min(count, scan->frames);
    for (uint64_t i = 0; i < used; ++i) x[i] = static_cast<double>(h[i]);
    std::vector<n60::fft::offline::Cplx> spectrum;
    if (!n60::fft::offline::realForward(x.data(), scan->size, spectrum)) return 0;
    for (uint64_t k = scan->lowBin; k <= scan->highBin && k < spectrum.size(); ++k) {
        const double p = spectrum[k].re * spectrum[k].re + spectrum[k].im * spectrum[k].im;
        if (p > scan->bestPower) {
            scan->bestPower = p;
            scan->bestBin = k;
        }
    }
    return 1;
}

extern "C" int32_t n60_export_headroom_finish(const n60_export_headroom_scan *scan, n60_export_headroom *out) {
    if (scan == nullptr || out == nullptr || scan->size == 0) return 0;
    const double peakDb = scan->bestPower > 0 ? 10.0 * std::log10(scan->bestPower) : -INFINITY;
    out->peakDb = peakDb;
    out->peakHz = static_cast<double>(scan->bestBin) * scan->sampleRate / static_cast<double>(scan->size);
    out->gainDb = std::isfinite(peakDb) ? std::min(0.0, N60_EXPORT_HEADROOM_TARGET_DB - peakDb) : 0.0;
    out->gainLinear = n60_export_db_to_gain(out->gainDb);
    return 1;
}

extern "C" double n60_export_db_to_gain(double db) { return std::pow(10.0, db / 20.0); }

extern "C" double n60_export_magnitude_db(const float *h, uint64_t count, double sample_rate, double hz) {
    if (h == nullptr || !(sample_rate > 0)) return -3000.0;
    double re = 0.0;
    double im = 0.0;
    const double w = 2.0 * kPi * hz / sample_rate;
    for (uint64_t n = 0; n < count; ++n) {
        const double a = w * static_cast<double>(n);
        re += static_cast<double>(h[n]) * std::cos(a);
        im -= static_cast<double>(h[n]) * std::sin(a);
    }
    return 10.0 * std::log10(std::max(re * re + im * im, 1e-300));
}

extern "C" int32_t n60_export_scale(const float *in, uint64_t count, double gain_linear, float *out) {
    if (out == nullptr || (in == nullptr && count != 0)) return 0;
    const float g = static_cast<float>(gain_linear);
    for (uint64_t i = 0; i < count; ++i) out[i] = in[i] * g;
    return 1;
}

// ---- Filter-file shell maths (v3, E21 S15 part 3n, G119): literal ports of APOExportWriter ----

extern "C" uint32_t n60_export_section_qs(uint32_t family, int32_t order, double *q, uint32_t capacity) {
    if (q == nullptr) return 0;
    int32_t bwOrder = 0, repeats = 0;
    if (family == N60_GRAPH_FILTER_BUTTERWORTH) {
        bwOrder = order;
        repeats = 1;
    } else if (family == N60_GRAPH_FILTER_LINKWITZ_RILEY) {
        if (order % 2 != 0) return 0;
        bwOrder = order / 2;
        repeats = 2;
    } else {
        return 0;
    }
    if (bwOrder < 2 || bwOrder > 8 || bwOrder % 2 != 0) return 0;
    const uint32_t count = static_cast<uint32_t>(repeats * (bwOrder / 2));
    if (capacity < count) return 0;
    uint32_t at = 0;
    for (int32_t r = 0; r < repeats; ++r) {
        for (int32_t k = 1; k <= bwOrder / 2; ++k) {
            q[at++] = 1.0 / (2.0 * std::cos(kPi * static_cast<double>(2 * k - 1) / static_cast<double>(2 * bwOrder)));
        }
    }
    return count;
}

extern "C" int32_t n60_export_scaled_copy(const float *reference, const float *path, uint64_t count, double *weight) {
    if (reference == nullptr || path == nullptr) {
        if (weight != nullptr) *weight = 0.0;
        return 0;
    }
    double refEnergy = 0.0;
    for (uint64_t n = 0; n < count; ++n) refEnergy += static_cast<double>(reference[n]) * static_cast<double>(reference[n]);
    double dot = 0.0, energy = 0.0;
    for (uint64_t n = 0; n < count; ++n) {
        const double h = path[n], r = reference[n];
        dot += h * r;
        energy += h * h;
    }
    const double k = refEnergy > 0.0 ? dot / refEnergy : 0.0;
    double residual = 0.0;
    for (uint64_t n = 0; n < count; ++n) {
        const double dlt = static_cast<double>(path[n]) - k * static_cast<double>(reference[n]);
        residual += dlt * dlt;
    }
    if (weight != nullptr) *weight = k;
    return (energy > 0.0 && residual / energy > N60_EXPORT_SCALED_COPY_TOLERANCE) ? 0 : 1;
}

// Parity with the Swift original it replaced: no fused multiply-add in the scaling (Apple clang here, CMake for the others).
#if defined(__clang__)
#pragma clang fp contract(off)
#endif
extern "C" int32_t n60_export_pcm24_tpdf(const float *const *channels, uint32_t channel_count, uint64_t frames, uint32_t seed,
                                         uint8_t *out) {
    if (channels == nullptr || out == nullptr || channel_count == 0) return 0;
    for (uint32_t c = 0; c < channel_count; ++c) {
        if (channels[c] == nullptr && frames > 0) return 0;
    }
    uint32_t rng = seed == 0 ? 1u : seed;
    auto uniform = [&rng]() -> float {
        rng ^= rng << 13;
        rng ^= rng >> 17;
        rng ^= rng << 5;
        return static_cast<float>(rng >> 8) / static_cast<float>(1u << 24);
    };
    uint64_t at = 0;
    for (uint64_t frame = 0; frame < frames; ++frame) {
        for (uint32_t c = 0; c < channel_count; ++c) {
            const float u1 = uniform();
            const float u2 = uniform();
            const double scaled = static_cast<double>(channels[c][frame]) * 8388608.0 + static_cast<double>(u1 - u2);
            const double rounded = std::round(scaled);
            const int32_t q = static_cast<int32_t>(std::max(-8388608.0, std::min(8388607.0, rounded)));
            out[at++] = static_cast<uint8_t>(q & 0xFF);
            out[at++] = static_cast<uint8_t>((q >> 8) & 0xFF);
            out[at++] = static_cast<uint8_t>((q >> 16) & 0xFF);
        }
    }
    return 1;
}
