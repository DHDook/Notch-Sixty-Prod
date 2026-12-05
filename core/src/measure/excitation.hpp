// Noise excitation tables shared by the generator stage and the moving-microphone average (E11 S7, E38 S1).
//
// Control or worker thread only: buildNoiseTable allocates (one inverse transform). noiseMagnitude is the single
// definition of each table's bin magnitudes, so the averager divides by exactly what the generator plays.
#ifndef N60_MEASURE_EXCITATION_HPP
#define N60_MEASURE_EXCITATION_HPP

#include <cmath>
#include <cstdint>

namespace n60::measure {

enum class NoiseShape : uint32_t {
    Pink,      // f^-1/2 with a second-order 10 Hz high-pass (generator types 1 and 4)
    BandPink,  // Pink with 4th-order zero-phase edges at low and high (types 2 and 6)
    BandWhite  // flat, the same 4th-order low edge and an 8th-order high edge (type 7, E38 S1 / Q8, G2)
};

// Relative bin magnitude at f > 0 before unit-RMS scaling. low and high are the generator's float edge parameters.
inline double noiseMagnitude(NoiseShape shape, double f, double low, double high) {
    if (shape == NoiseShape::BandWhite) {
        // E38 G2 (owner, 5 Dec 2026): white has no 1/f slope to help, so its high edge is 8th order (48 dB one
        // octave up, still -3.01 dB at the edge) to be at least 40 dB down one octave above 20 kHz like pink.
        const double a = std::pow(low / f, 8.0);    // order 4
        const double b = std::pow(f / high, 16.0);  // order 8
        return 1.0 / std::sqrt((1.0 + a) * (1.0 + b));
    }
    double mag = 1.0 / std::sqrt(f);
    const double hp = 10.0 / f;
    mag /= std::sqrt(1.0 + hp * hp * hp * hp);  // second-order 10 Hz high-pass
    if (shape == NoiseShape::BandPink) {
        const double a = std::pow(low / f, 8.0);   // order 4 per edge
        const double b = std::pow(f / high, 8.0);
        mag /= std::sqrt((1.0 + a) * (1.0 + b));
    }
    return mag;
}

// Builds a periodic table of n frames (a power of two, 4 .. 2^24): bin magnitudes from noiseMagnitude at
// f = rate k / n (DC zero), seeded uniform random phases (PCG32 stream 0x7F4A7C15), inverse real transform, then
// scaled to unit RMS. Writes n floats. Returns false on a bad size (out is then left zero).
bool buildNoiseTable(NoiseShape shape, double rate, uint32_t n, double low, double high, uint64_t seed, float *out);

// Exact DFT magnitude |X_k| of that unit-RMS table (unnormalised forward transform of one period), k = 0 .. n/2:
// n m_k / sqrt(m_0^2 + m_{n/2}^2 + 2 sum_{0<k<n/2} m_k^2). Writes n/2 + 1 values. The table differs from it only by
// float rounding.
void noiseTableMagnitude(NoiseShape shape, double rate, uint32_t n, double low, double high, double *magnitude);

}  // namespace n60::measure

#endif
