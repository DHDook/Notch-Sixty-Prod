// Noise excitation tables (E11 S7 generator, moved here in E38 S1 so the moving-microphone average shares the exact
// magnitudes). Portable C++20, offline FFT; allocates, never called from an audio callback.
//
// Derivation: |X[k]| from noiseMagnitude, phases uniform from a seeded PCG32 stream (O'Neill 2014), Nyquist bin real
// with a random sign, inverse real FFT, then scaled to unit RMS. By Parseval (sum x^2 = (1/n) sum |X|^2 over all n
// bins) a unit-RMS table has sum |X|^2 = n^2, which gives noiseTableMagnitude's closed form.
#include "excitation.hpp"

#include <algorithm>
#include <vector>

#include "offline_fft.hpp"

namespace n60::measure {
namespace {

constexpr double kPi = 3.14159265358979323846264338327950288;

struct Pcg {
    uint64_t state;
    uint64_t inc;
};

uint32_t pcgNext(Pcg &g) {
    const uint64_t old = g.state;
    g.state = old * 6364136223846793005ULL + g.inc;
    const uint32_t xs = static_cast<uint32_t>(((old >> 18u) ^ old) >> 27u);
    const uint32_t rot = static_cast<uint32_t>(old >> 59u);
    return (xs >> rot) | (xs << ((-rot) & 31u));
}

void pcgSeed(Pcg &g, uint64_t seed, uint64_t stream) {
    g.state = 0;
    g.inc = (stream << 1u) | 1u;
    pcgNext(g);
    g.state += seed;
    pcgNext(g);
}

}  // namespace

bool buildNoiseTable(NoiseShape shape, double rate, uint32_t n, double low, double high, uint64_t seed, float *out) {
    if (out == nullptr || n < 4 || (n & (n - 1)) != 0) return false;
    std::fill(out, out + n, 0.0f);
    std::vector<fft::offline::Cplx> spec(n / 2 + 1);
    Pcg rng;
    pcgSeed(rng, seed, 0x7F4A7C15u);
    spec[0] = {0.0, 0.0};
    for (uint32_t k = 1; k <= n / 2; ++k) {
        const double f = rate * double(k) / double(n);
        const double mag = noiseMagnitude(shape, f, low, high);
        if (k == n / 2) {
            spec[k] = {mag * ((pcgNext(rng) & 1u) ? 1.0 : -1.0), 0.0};  // Nyquist bin is real
        } else {
            const double ph = 2.0 * kPi * (double(pcgNext(rng)) / 4294967296.0);
            spec[k] = {mag * std::cos(ph), mag * std::sin(ph)};
        }
    }
    std::vector<double> x;
    if (!fft::offline::realInverse(spec, n, x)) return false;
    double e = 0.0;
    for (double v : x) e += v * v;
    const double scale = e > 0.0 ? 1.0 / std::sqrt(e / double(n)) : 0.0;
    for (uint32_t i = 0; i < n; ++i) out[i] = static_cast<float>(x[i] * scale);
    return true;
}

void noiseTableMagnitude(NoiseShape shape, double rate, uint32_t n, double low, double high, double *magnitude) {
    const uint32_t half = n / 2;
    magnitude[0] = 0.0;
    double e = 0.0;
    for (uint32_t k = 1; k <= half; ++k) {
        const double m = noiseMagnitude(shape, rate * double(k) / double(n), low, high);
        magnitude[k] = m;
        e += (k == half ? 1.0 : 2.0) * m * m;
    }
    const double scale = e > 0.0 ? double(n) / std::sqrt(e) : 0.0;
    for (uint32_t k = 1; k <= half; ++k) magnitude[k] *= scale;
}

}  // namespace n60::measure
