// E38 I15 S34: two-tone intermodulation (SMPTE IMD) and difference-frequency distortion (DFD)
// (n60/measure.h v29, "Two-tone intermodulation").
//
// Off-thread measurement maths, not a graph stage: allocates (spectra, window), never throws, no locks,
// deterministic (no noise source; bins and periods summed in index order).
//
// Derivation. One period of N samples holds two sines on exact DFT bins b1 and b2, so the signal is exactly periodic
// in N and every integer combination m b1 + n b2 is itself a bin: a memoryless nonlinearity y = x + a2 x^2 + a3 x^3
// puts its products on bins, never between them. SMPTE RP 120 (and the two-tone method of IEC 60268-21): low tone f1
// and high tone f2 in the ratio 4:1; the products sit at f2 +- n f1 and each order dn is the sum of the two sidebands
// over the amplitude at f2. The CCIF twin-tone method (IEC 60268-21, difference-frequency distortion): two equal
// tones close together at the top of the band; the second-order product is f2 - f1 and the third-order products are
// 2 f1 - f2 and 2 f2 - f1, referred to the sum of the two tone amplitudes.
//
// For a polynomial y = x + a2 x^2 + a3 x^3 and tones A1 sin(w1 t) + A2 sin(w2 t): the DFD difference product has
// amplitude a2 A1 A2 and the third-order products 3 a3 A1^2 A2 / 4 and 3 a3 A1 A2^2 / 4 (the closed forms the
// tests compare against). Analysis windows whole periods with a 4-term Blackman-Harris window (sidelobes below -92 dB,
// so the strong tones do not leak onto products) and averages the power spectra, as the multitone does, so a
// separate-clock microphone's drift of 100 ppm (about one bin at 7 kHz) only moves a tone inside its guard bins. A
// product owns its bin +- guard_bins. Each product's local noise floor is the median per-bin power of the bins within
// +- 20 clear of every tone and product, corrected from median to mean for a chi-square average of the periods; a
// product within 3 dB of it is reported as below noise (an upper bound, never a value).
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "n60/measure.h"
#include "offline_fft.hpp"

namespace {

using n60::fft::offline::Cplx;

constexpr double kPi = 3.14159265358979323846;
constexpr uint32_t kPeriodMin = 4096u;
constexpr uint32_t kPeriodMax = 1u << 21;
constexpr int32_t kNoiseSpan = 20;
constexpr double kNoiseMarginPower = 2.0;  // 3 dB

bool isPow2(uint32_t v) { return v != 0 && (v & (v - 1)) == 0; }

double fullHigh(double fs) { return std::min(20000.0, 0.45 * fs); }

bool validParams(const n60_measure_twotone_params *p) {
    if (p == nullptr || p->struct_size < sizeof(n60_measure_twotone_params)) return false;
    if (p->kind != N60_MEASURE_TWOTONE_SMPTE && p->kind != N60_MEASURE_TWOTONE_DFD) return false;
    const double fs = p->sample_rate;
    if (!std::isfinite(fs) || fs < 8000.0 || fs > 768000.0) return false;
    if (!isPow2(p->period_frames) || p->period_frames < kPeriodMin || p->period_frames > kPeriodMax) return false;
    if (!std::isfinite(p->band_low_hz) || !std::isfinite(p->band_high_hz) || p->band_low_hz < 0.0 ||
        !(p->band_high_hz > p->band_low_hz))
        return false;
    if (p->guard_bins < 2u || p->guard_bins > 16u) return false;
    if (!std::isfinite(p->peak_dbfs) || p->peak_dbfs > 0.0 || p->peak_dbfs < -120.0) return false;
    return true;
}

struct Plan {
    uint32_t f1Bin = 0, f2Bin = 0;
    double a1 = 1.0, a2 = 1.0;
    uint32_t count = 0;
    n60_measure_twotone_product products[N60_MEASURE_TWOTONE_MAX_PRODUCTS];
};

void setProduct(Plan &plan, int32_t order, int32_t side, int64_t bin, double df, double limitHz) {
    n60_measure_twotone_product &p = plan.products[plan.count++];
    p = n60_measure_twotone_product{};
    p.order_index = order;
    p.side = side;
    p.bin = bin > 0 ? static_cast<uint32_t>(bin) : 0u;
    p.frequency_hz = static_cast<double>(bin) * df;
    p.measured = (bin > 0 && p.frequency_hz <= limitHz * (1.0 + 1e-9)) ? 1u : 0u;
    p.level_db = -300.0;
}

// Tone and product bins; N60_MEASURE_ERR_BAND_TOO_NARROW when the pair or its products do not fit.
int32_t makePlan(const n60_measure_twotone_params *p, Plan &plan) {
    plan = Plan{};
    const double fs = p->sample_rate;
    const double df = fs / static_cast<double>(p->period_frames);
    const double top = fullHigh(fs);
    const double fL = p->band_low_hz;
    const double fH = std::min(p->band_high_hz, top);
    double f1 = 0.0, f2 = 0.0;
    if (p->kind == N60_MEASURE_TWOTONE_SMPTE) {
        f1 = std::max(60.0, 2.0 * fL);
        f2 = std::min(7000.0, fH / 2.0);
        if (!(f2 > 4.0 * f1)) return N60_MEASURE_ERR_BAND_TOO_NARROW;
    } else {
        f2 = (p->band_high_hz >= top * (1.0 - 1e-9)) ? top : std::min(0.7 * fH, top);
        f1 = f2 - std::max(80.0, f2 / 20.0);
        if (f1 < fL || f1 < 2.0 * (f2 - f1) || f2 <= fL) return N60_MEASURE_ERR_BAND_TOO_NARROW;
    }
    const auto b1 = static_cast<int64_t>(std::llround(f1 / df));
    const auto b2 = static_cast<int64_t>(std::llround(f2 / df));
    plan.f1Bin = static_cast<uint32_t>(b1);
    plan.f2Bin = static_cast<uint32_t>(b2);
    const double limit = 0.45 * fs;  // a product above 0.45 fs is not measured
    if (p->kind == N60_MEASURE_TWOTONE_SMPTE) {
        plan.a1 = 4.0;
        plan.a2 = 1.0;
        for (int32_t n = 1; n <= 4; ++n) {
            setProduct(plan, n, -1, b2 - n * b1, df, limit);
            setProduct(plan, n, +1, b2 + n * b1, df, limit);
        }
    } else {
        setProduct(plan, 2, -1, b2 - b1, df, limit);
        setProduct(plan, 3, -1, 2 * b1 - b2, df, limit);
        setProduct(plan, 3, +1, 2 * b2 - b1, df, limit);
    }
    // Every measured product and both tones must be separated enough that their guard windows never overlap.
    const int64_t g = p->guard_bins;
    const int64_t half = static_cast<int64_t>(p->period_frames / 2u);
    std::vector<int64_t> bins{b1, b2};
    for (uint32_t i = 0; i < plan.count; ++i)
        if (plan.products[i].measured != 0u) bins.push_back(static_cast<int64_t>(plan.products[i].bin));
    for (int64_t b : bins)
        if (b < g + 2 || b > half - g - 2) return N60_MEASURE_ERR_BAND_TOO_NARROW;
    for (size_t i = 0; i < bins.size(); ++i)
        for (size_t j = i + 1u; j < bins.size(); ++j)
            if (std::llabs(bins[i] - bins[j]) < 2 * g + 1) return N60_MEASURE_ERR_BAND_TOO_NARROW;
    return N60_MEASURE_OK;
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
double ampDb(double ratio) { return ratio > 1e-15 ? 20.0 * std::log10(ratio) : -300.0; }

// Median of a Gamma(k, 1/k) variable over its mean (k periods averaged), the chi-square median approximation.
double medianOverMean(uint32_t k) {
    const double kk = static_cast<double>(k);
    return (kk - 1.0 / 3.0 + 8.0 / (405.0 * kk)) / kk;
}

}  // namespace

extern "C" {

void n60_measure_twotone_defaults(uint32_t kind, double sample_rate, double peak_dbfs, n60_measure_twotone_params *params) {
    if (params == nullptr) return;
    *params = n60_measure_twotone_params{};
    params->struct_size = sizeof(n60_measure_twotone_params);
    params->kind = kind;
    params->sample_rate = sample_rate;
    params->period_frames = n60_measure_multitone_period(sample_rate);
    params->band_low_hz = 20.0;
    params->band_high_hz = std::isfinite(sample_rate) ? fullHigh(sample_rate) : 20000.0;
    params->peak_dbfs = peak_dbfs;
    params->guard_bins = 4u;
}

int32_t n60_measure_twotone_tones(const n60_measure_twotone_params *params, n60_measure_twotone_plan *out) {
    if (out == nullptr || !validParams(params)) return N60_MEASURE_ERR_ARGUMENT;
    *out = n60_measure_twotone_plan{};
    Plan plan;
    const int32_t rc = makePlan(params, plan);
    if (rc != N60_MEASURE_OK) return rc;
    const double df = params->sample_rate / static_cast<double>(params->period_frames);
    out->struct_size = sizeof(n60_measure_twotone_plan);
    out->kind = params->kind;
    out->period_frames = params->period_frames;
    out->f1_bin = plan.f1Bin;
    out->f2_bin = plan.f2Bin;
    out->f1_hz = static_cast<double>(plan.f1Bin) * df;
    out->f2_hz = static_cast<double>(plan.f2Bin) * df;
    out->f1_amplitude = plan.a1;
    out->f2_amplitude = plan.a2;
    out->product_count = plan.count;
    for (uint32_t i = 0; i < plan.count; ++i) out->products[i] = plan.products[i];
    return N60_MEASURE_OK;
}

int32_t n60_measure_twotone_generate(const n60_measure_twotone_params *params, float *out, uint64_t capacity) {
    if (!validParams(params) || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    const uint32_t n = params->period_frames;
    if (capacity < n) return N60_MEASURE_ERR_CAPACITY;
    Plan plan;
    const int32_t rc = makePlan(params, plan);
    if (rc != N60_MEASURE_OK) return rc;
    std::vector<double> x;
    x.resize(n);
    double peak = 0.0;
    for (uint32_t i = 0; i < n; ++i) {
        // Phase index modulo the period keeps every tone exactly on its bin.
        const uint64_t k1 = (static_cast<uint64_t>(plan.f1Bin) * i) % n;
        const uint64_t k2 = (static_cast<uint64_t>(plan.f2Bin) * i) % n;
        const double v = plan.a1 * std::sin(2.0 * kPi * static_cast<double>(k1) / static_cast<double>(n)) +
                         plan.a2 * std::sin(2.0 * kPi * static_cast<double>(k2) / static_cast<double>(n));
        x[i] = v;
        peak = std::max(peak, std::fabs(v));
    }
    if (!(peak > 0.0)) return N60_MEASURE_ERR_UNUSABLE_EXCITATION;
    const double scale = std::pow(10.0, params->peak_dbfs / 20.0) / peak;
    for (uint32_t i = 0; i < n; ++i) out[i] = static_cast<float>(x[i] * scale);
    return N60_MEASURE_OK;
}

int32_t n60_measure_twotone_analyze(const n60_measure_twotone_params *params, const float *capture, uint64_t count,
                                    uint64_t start_frame, uint32_t periods, n60_measure_twotone_result *out) {
    if (out != nullptr) *out = n60_measure_twotone_result{};
    if (!validParams(params) || capture == nullptr || periods == 0u || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    const uint32_t n = params->period_frames;
    if (start_frame > count || (count - start_frame) / n < periods) return N60_MEASURE_ERR_SIZE;
    Plan plan;
    const int32_t rc = makePlan(params, plan);
    if (rc != N60_MEASURE_OK) return rc;

    std::vector<double> window, frame, power;
    std::vector<Cplx> spectrum;
    n60::fft::offline::RealPlan fftPlan;
    blackmanHarris(n, window);
    frame.resize(n);
    spectrum.resize(n / 2u + 1u);
    power.assign(n / 2u + 1u, 0.0);
    double windowEnergy = 0.0;
    for (double w : window) windowEnergy += w * w;
    if (!n60::fft::offline::realPlanInit(fftPlan, n)) return N60_MEASURE_ERR_ALLOC;
    for (uint32_t p = 0; p < periods; ++p) {
        const float *src = capture + start_frame + static_cast<uint64_t>(p) * n;
        for (uint32_t i = 0; i < n; ++i) frame[i] = static_cast<double>(src[i]) * window[i];
        if (!n60::fft::offline::realForwardPlanned(fftPlan, frame.data(), spectrum.data())) return N60_MEASURE_ERR_ALLOC;
        for (size_t k = 0; k < power.size(); ++k) power[k] += spectrum[k].re * spectrum[k].re + spectrum[k].im * spectrum[k].im;
    }
    const double fullScaleSine = static_cast<double>(n) * windowEnergy / 4.0 * static_cast<double>(periods);
    const int64_t g = params->guard_bins;
    const int64_t half = static_cast<int64_t>(n / 2u);
    auto windowPower = [&](uint32_t bin) {
        double s = 0.0;
        for (int64_t k = static_cast<int64_t>(bin) - g; k <= static_cast<int64_t>(bin) + g; ++k)
            if (k >= 0 && k <= half) s += power[static_cast<size_t>(k)];
        return s;
    };
    const double p1 = windowPower(plan.f1Bin);
    const double p2 = windowPower(plan.f2Bin);
    const bool smpte = params->kind == N60_MEASURE_TWOTONE_SMPTE;
    const double a1 = std::sqrt(p1), a2 = std::sqrt(p2);
    const double reference = smpte ? a2 : a1 + a2;
    if (!(reference > 0.0) || !std::isfinite(reference)) return N60_MEASURE_ERR_UNUSABLE_EXCITATION;

    // Bins owned by a tone or measured product (excluded from the noise estimates).
    std::vector<int64_t> owned{static_cast<int64_t>(plan.f1Bin), static_cast<int64_t>(plan.f2Bin)};
    for (uint32_t i = 0; i < plan.count; ++i)
        if (plan.products[i].measured != 0u) owned.push_back(static_cast<int64_t>(plan.products[i].bin));
    const double med = medianOverMean(periods);
    const double binsPerWindow = static_cast<double>(2 * g + 1);

    out->struct_size = sizeof(n60_measure_twotone_result);
    out->kind = params->kind;
    out->periods_used = periods;
    out->product_count = plan.count;
    out->f1_db = powerDb(p1 / fullScaleSine);
    out->f2_db = powerDb(p2 / fullScaleSine);
    std::vector<double> floorBins;
    for (uint32_t i = 0; i < plan.count; ++i) {
        n60_measure_twotone_product pr = plan.products[i];
        if (pr.measured != 0u) {
            const double pp = windowPower(pr.bin);
            pr.ratio = std::sqrt(pp) / reference;
            pr.level_db = ampDb(pr.ratio);
            floorBins.clear();
            for (int64_t k = static_cast<int64_t>(pr.bin) - kNoiseSpan; k <= static_cast<int64_t>(pr.bin) + kNoiseSpan; ++k) {
                if (k < 1 || k >= half) continue;
                bool clear = true;
                for (int64_t o : owned)
                    if (std::llabs(k - o) <= g) {
                        clear = false;
                        break;
                    }
                if (clear) floorBins.push_back(power[static_cast<size_t>(k)]);
            }
            if (floorBins.size() >= 8u) {
                const size_t mid = floorBins.size() / 2u;
                std::nth_element(floorBins.begin(), floorBins.begin() + static_cast<std::ptrdiff_t>(mid), floorBins.end());
                double median = floorBins[mid];
                if (floorBins.size() % 2u == 0u) {
                    const double lower = *std::max_element(floorBins.begin(), floorBins.begin() + static_cast<std::ptrdiff_t>(mid));
                    median = 0.5 * (median + lower);
                }
                const double noisePower = median / med * binsPerWindow;
                pr.noise_db = ampDb(std::sqrt(noisePower) / reference);
                pr.below_noise = pp < kNoiseMarginPower * noisePower ? 1u : 0u;
            } else {
                pr.noise_db = -300.0;
            }
        }
        out->products[i] = pr;
    }

    // Percentages. dn sums the measured sidebands of order n (SMPTE) or the named products (DFD).
    auto sumOf = [&](int32_t order, double &ratio, uint32_t &upper) {
        ratio = 0.0;
        upper = 0u;
        for (uint32_t i = 0; i < out->product_count; ++i) {
            const n60_measure_twotone_product &pr = out->products[i];
            if (pr.order_index != order || pr.measured == 0u) continue;
            ratio += pr.ratio;
            if (pr.below_noise != 0u) upper = 1u;
        }
    };
    double d2 = 0.0, d3 = 0.0, total = 0.0;
    uint32_t u2 = 0u, u3 = 0u, ut = 0u;
    if (smpte) {
        double dn[5] = {0.0, 0.0, 0.0, 0.0, 0.0};
        uint32_t un[5] = {0u, 0u, 0u, 0u, 0u};
        double sq = 0.0;
        for (int32_t k = 1; k <= 4; ++k) {
            sumOf(k, dn[k], un[k]);
            sq += dn[k] * dn[k];
            ut |= un[k];
        }
        d2 = dn[1];
        u2 = un[1];
        d3 = dn[2];
        u3 = un[2];
        total = std::sqrt(sq);
    } else {
        sumOf(2, d2, u2);
        sumOf(3, d3, u3);
        total = std::sqrt(d2 * d2 + d3 * d3);
        ut = u2 | u3;
        for (uint32_t i = 0; i < out->product_count; ++i)
            if (out->products[i].measured == 0u) out->upper_unmeasured = 1u;
    }
    out->d2_percent = 100.0 * d2;
    out->d3_percent = 100.0 * d3;
    out->total_percent = 100.0 * total;
    out->d2_db = ampDb(d2);
    out->d3_db = ampDb(d3);
    out->total_db = ampDb(total);
    out->d2_upper_bound = u2;
    out->d3_upper_bound = u3;
    out->total_upper_bound = ut;
    return N60_MEASURE_OK;
}

}  // extern "C"
