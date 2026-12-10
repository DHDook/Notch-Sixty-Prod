// Power spectrum, spectrum plan and linear convolution (E21 S14 part 2, gaps G6 and G78); complex DFT plan (E21 S14
// part 5, G90: the shell's last Accelerate DFT users call it).
//
// Shell analysis maths that used Accelerate call these instead. Offline: control or worker threads only. Create and
// the one-shot functions allocate; n60_measure_spectrum_plan_power allocates nothing. Deterministic per FFT backend
// (fixed summation order, no threads): the plan path always uses the in-house transform, and n60_measure_convolve uses
// the build's offline FFT (vDSP where N60_FFT_VDSP is set), so its output can differ by rounding between builds.
// Never throws across the C boundary (-fno-exceptions). A failed std::vector allocation ends the process, as in the
// other offline measurement maths; N60_MEASURE_ERR_ALLOC is returned only where a plan or checked buffer reports it.
#include <cmath>
#include <cstdint>
#include <new>
#include <vector>

#include "offline_fft.hpp"
#include "n60/measure.h"

using n60::fft::offline::Cplx;

struct n60_measure_spectrum_plan {
    n60::fft::offline::RealPlan real;
    std::vector<double> input;
    std::vector<Cplx> spectrum;
};

// Complex out-of-place DFT of one power-of-two size, in double precision: iterative radix-2, twiddles and work buffer
// allocated once at create, so execute allocates nothing. Unnormalised in both directions (as vDSP_DFT_Execute): the
// forward sign is exp(-i), the inverse exp(+i), and the caller scales the inverse by 1/size. Fixed summation order.
struct n60_measure_dft_plan {
    uint64_t n = 0;
    std::vector<Cplx> twiddles;  // exp(-2 pi i k / n), k < n/2
    std::vector<Cplx> work;
};

namespace {

bool validSpectrumSize(uint64_t size) {
    return size >= 4 && size <= N60_MEASURE_MAX_TRANSFORM && (size & (size - 1)) == 0;
}

// The vectors are sized by assign(); under -fno-exceptions a failed allocation ends the process (see the file header).
int32_t planInit(n60_measure_spectrum_plan &plan, uint64_t size) {
    if (!n60::fft::offline::realPlanInit(plan.real, size)) return N60_MEASURE_ERR_ALLOC;
    plan.input.assign(size, 0.0);
    plan.spectrum.assign(size / 2 + 1, Cplx{0.0, 0.0});
    if (plan.input.size() != size || plan.spectrum.size() != size / 2 + 1) return N60_MEASURE_ERR_ALLOC;
    return N60_MEASURE_OK;
}

void powerFrom(n60_measure_spectrum_plan &plan, double *power_out) {
    const uint64_t bins = plan.real.n / 2 + 1;
    for (uint64_t k = 0; k < bins; ++k) {
        const Cplx c = plan.spectrum[k];
        power_out[k] = c.re * c.re + c.im * c.im;
    }
}

bool validDftSize(uint64_t size) {
    return size >= 2 && size <= N60_MEASURE_MAX_TRANSFORM && (size & (size - 1)) == 0;
}

}  // namespace

extern "C" {

int32_t n60_measure_dft_plan_create(uint64_t size, n60_measure_dft_plan **plan_out) {
    if (plan_out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    *plan_out = nullptr;
    if (!validDftSize(size)) return size > N60_MEASURE_MAX_TRANSFORM ? N60_MEASURE_ERR_SIZE : N60_MEASURE_ERR_ARGUMENT;
    auto *plan = new (std::nothrow) n60_measure_dft_plan;
    if (plan == nullptr) return N60_MEASURE_ERR_ALLOC;
    plan->n = size;
    plan->twiddles.assign(size / 2, Cplx{1.0, 0.0});
    plan->work.assign(size, Cplx{0.0, 0.0});
    if (plan->twiddles.size() != size / 2 || plan->work.size() != size) {
        delete plan;
        return N60_MEASURE_ERR_ALLOC;
    }
    const double step = -2.0 * 3.14159265358979323846 / static_cast<double>(size);
    for (uint64_t k = 0; k < size / 2; ++k) {
        plan->twiddles[k] = Cplx{std::cos(step * static_cast<double>(k)), std::sin(step * static_cast<double>(k))};
    }
    *plan_out = plan;
    return N60_MEASURE_OK;
}

void n60_measure_dft_plan_destroy(n60_measure_dft_plan *plan) { delete plan; }

uint64_t n60_measure_dft_plan_size(const n60_measure_dft_plan *plan) { return plan == nullptr ? 0 : plan->n; }

int32_t n60_measure_dft_plan_execute(n60_measure_dft_plan *plan, int32_t inverse, const float *in_re,
                                     const float *in_im, float *out_re, float *out_im) {
    if (plan == nullptr || in_re == nullptr || in_im == nullptr || out_re == nullptr || out_im == nullptr) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    const uint64_t n = plan->n;
    Cplx *w = plan->work.data();
    // Bit-reversed load (the inputs are read fully before any output is written, so aliasing is safe).
    uint64_t bits = 0;
    while ((1ull << bits) < n) ++bits;
    for (uint64_t i = 0; i < n; ++i) {
        uint64_t r = 0;
        for (uint64_t b = 0; b < bits; ++b) r |= ((i >> b) & 1ull) << (bits - 1 - b);
        w[r] = Cplx{static_cast<double>(in_re[i]), static_cast<double>(in_im[i])};
    }
    const double sign = inverse != 0 ? -1.0 : 1.0;  // the stored twiddles are the forward ones
    for (uint64_t len = 2; len <= n; len <<= 1) {
        const uint64_t half = len / 2;
        const uint64_t stride = n / len;
        for (uint64_t base = 0; base < n; base += len) {
            for (uint64_t k = 0; k < half; ++k) {
                const Cplx t = plan->twiddles[k * stride];
                const double wr = t.re;
                const double wi = sign * t.im;
                const Cplx a = w[base + k];
                const Cplx b = w[base + k + half];
                const double br = b.re * wr - b.im * wi;
                const double bi = b.re * wi + b.im * wr;
                w[base + k] = Cplx{a.re + br, a.im + bi};
                w[base + k + half] = Cplx{a.re - br, a.im - bi};
            }
        }
    }
    for (uint64_t i = 0; i < n; ++i) {
        out_re[i] = static_cast<float>(w[i].re);
        out_im[i] = static_cast<float>(w[i].im);
    }
    return N60_MEASURE_OK;
}

int32_t n60_measure_spectrum_plan_create(uint64_t size, n60_measure_spectrum_plan **plan_out) {
    if (plan_out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    *plan_out = nullptr;
    if (!validSpectrumSize(size)) return size > N60_MEASURE_MAX_TRANSFORM ? N60_MEASURE_ERR_SIZE : N60_MEASURE_ERR_ARGUMENT;
    auto *plan = new (std::nothrow) n60_measure_spectrum_plan;
    if (plan == nullptr) return N60_MEASURE_ERR_ALLOC;
    const int32_t status = planInit(*plan, size);
    if (status != N60_MEASURE_OK) {
        delete plan;
        return status;
    }
    *plan_out = plan;
    return N60_MEASURE_OK;
}

void n60_measure_spectrum_plan_destroy(n60_measure_spectrum_plan *plan) { delete plan; }

uint64_t n60_measure_spectrum_plan_size(const n60_measure_spectrum_plan *plan) {
    return plan == nullptr ? 0 : plan->real.n;
}

int32_t n60_measure_spectrum_plan_power(n60_measure_spectrum_plan *plan, const float *x, double *power_out) {
    if (plan == nullptr || x == nullptr || power_out == nullptr || plan->real.n < 4) return N60_MEASURE_ERR_ARGUMENT;
    const uint64_t n = plan->real.n;
    for (uint64_t i = 0; i < n; ++i) plan->input[i] = static_cast<double>(x[i]);
    if (!n60::fft::offline::realForwardPlanned(plan->real, plan->input.data(), plan->spectrum.data())) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    powerFrom(*plan, power_out);
    return N60_MEASURE_OK;
}

int32_t n60_measure_power_spectrum(const float *x, uint64_t count, uint64_t size, double *power_out,
                                   uint64_t capacity) {
    if ((x == nullptr && count > 0) || power_out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (!validSpectrumSize(size)) return size > N60_MEASURE_MAX_TRANSFORM ? N60_MEASURE_ERR_SIZE : N60_MEASURE_ERR_ARGUMENT;
    if (capacity < size / 2 + 1) return N60_MEASURE_ERR_CAPACITY;
    n60_measure_spectrum_plan plan;
    const int32_t status = planInit(plan, size);
    if (status != N60_MEASURE_OK) return status;
    const uint64_t used = count < size ? count : size;
    for (uint64_t i = 0; i < used; ++i) plan.input[i] = static_cast<double>(x[i]);
    if (!n60::fft::offline::realForwardPlanned(plan.real, plan.input.data(), plan.spectrum.data())) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    powerFrom(plan, power_out);
    return N60_MEASURE_OK;
}

int32_t n60_measure_convolve(const float *a, uint64_t a_count, const float *b, uint64_t b_count, float *out,
                             uint64_t out_capacity, uint64_t *out_count) {
    if (a == nullptr || b == nullptr || out == nullptr || out_count == nullptr || a_count == 0 || b_count == 0) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    if (a_count > N60_MEASURE_MAX_TRANSFORM || b_count > N60_MEASURE_MAX_TRANSFORM) return N60_MEASURE_ERR_SIZE;
    const uint64_t count = a_count + b_count - 1;
    if (out_capacity < count) return N60_MEASURE_ERR_CAPACITY;
    const bool aShort = a_count <= b_count;
    const float *shortIn = aShort ? a : b;
    const float *longIn = aShort ? b : a;
    const uint64_t shortCount = aShort ? a_count : b_count;
    const uint64_t longCount = aShort ? b_count : a_count;
    if (shortCount <= 32) {
        // Direct: out[n] = sum over the short input, in index order, accumulated in double.
        for (uint64_t n = 0; n < count; ++n) {
            double acc = 0.0;
            const uint64_t lo = n >= longCount ? n - longCount + 1 : 0;
            const uint64_t hi = n < shortCount ? n : shortCount - 1;
            for (uint64_t i = lo; i <= hi; ++i) acc += static_cast<double>(shortIn[i]) * static_cast<double>(longIn[n - i]);
            out[n] = static_cast<float>(acc);
        }
        *out_count = count;
        return N60_MEASURE_OK;
    }
    uint64_t size = 0;
    const int32_t sizeStatus = n60_measure_transform_size(count, &size);
    if (sizeStatus != N60_MEASURE_OK) return sizeStatus;
    std::vector<Cplx> sa;
    std::vector<Cplx> sb;
    {
        std::vector<double> buffer(size, 0.0);
        for (uint64_t i = 0; i < a_count; ++i) buffer[i] = a[i];
        if (!n60::fft::offline::realForward(buffer.data(), size, sa)) return N60_MEASURE_ERR_ALLOC;
        for (uint64_t i = 0; i < size; ++i) buffer[i] = i < b_count ? static_cast<double>(b[i]) : 0.0;
        if (!n60::fft::offline::realForward(buffer.data(), size, sb)) return N60_MEASURE_ERR_ALLOC;
    }
    for (size_t k = 0; k < sa.size(); ++k) {
        const Cplx x = sa[k];
        const Cplx y = sb[k];
        sa[k] = Cplx{x.re * y.re - x.im * y.im, x.re * y.im + x.im * y.re};
    }
    std::vector<double> result;
    if (!n60::fft::offline::realInverse(sa, size, result)) return N60_MEASURE_ERR_ALLOC;
    for (uint64_t i = 0; i < count; ++i) out[i] = static_cast<float>(result[i]);
    *out_count = count;
    return N60_MEASURE_OK;
}

}  // extern "C"
