// E38 S17: the STFT building blocks shared by the E14 upmixer and the I7b separator (docs/epics/E38.md design note I7b).
// sqrt-Hann analysis and synthesis at hop n/4 (a periodic Hann at that hop sums to 2, folded into the synthesis window),
// a windowed copy out of a sample ring, and the overlap-add accumulator with its hop queue. Extracted unchanged from
// upmix::Engine: the upmixer's output is bit-identical (core/tests/test_upmix_stft_identity.cpp).
//
// Realtime documentation (docs/REALTIME_RULES.md):
//  - allocation: none. Every function works on caller-owned memory; `windows` is control thread (it calls libm).
//  - synchronisation: none. The caller owns every buffer.
//  - latency: the caller's: one frame between a sample entering the ring and its first complete output (n samples).
//  - sample rate / channels: not applicable; the helpers know only n.
//  - reset: stateless; the caller clears its rings and accumulators.
#ifndef N60_CORE_STFT_HPP
#define N60_CORE_STFT_HPP

#include <cmath>
#include <cstdint>

#include "../platform/rt.hpp"

namespace n60::stft {

// Control thread. sqrt(periodic Hann) analysis window and the synthesis window (half the same shape), n floats each.
inline void windows(uint32_t n, float *analysis, float *synthesis) {
    constexpr double kPi = 3.14159265358979323846;
    for (uint32_t i = 0; i < n; ++i) {
        const double h = 0.5 * (1.0 - std::cos(2.0 * kPi * i / n));
        analysis[i] = static_cast<float>(std::sqrt(h));
        synthesis[i] = static_cast<float>(0.5 * std::sqrt(h));
    }
}

// dst[i] = ring[(start + i) mod ringSize] * window[i] for i in [0, n). start < ringSize, n <= ringSize.
inline void analyse(const float *ring, uint32_t ringSize, uint32_t start, const float *window, uint32_t n, float *dst)
    N60_RT_NONBLOCKING {
    uint32_t first = ringSize - start;
    if (first > n) first = n;
    for (uint32_t i = 0; i < first; ++i) dst[i] = ring[start + i] * window[i];
    for (uint32_t i = first; i < n; ++i) dst[i] = ring[i - first] * window[i];
}

// ola[i] += frame[i] * synthesis[i].
inline void overlapAdd(float *ola, const float *frame, const float *synthesis, uint32_t n) N60_RT_NONBLOCKING {
    for (uint32_t i = 0; i < n; ++i) ola[i] += frame[i] * synthesis[i];
}

// The first hop of the accumulator is final: queue it at fifo[(writePos + i) & fifoMask], then slide the accumulator down
// one hop and clear its tail.
inline void popHop(float *ola, uint32_t n, uint32_t hop, float *fifo, uint32_t fifoMask, uint32_t writePos) N60_RT_NONBLOCKING {
    for (uint32_t i = 0; i < hop; ++i) fifo[(writePos + i) & fifoMask] = ola[i];
    for (uint32_t i = 0; i + hop < n; ++i) ola[i] = ola[i + hop];
    for (uint32_t i = n - hop; i < n; ++i) ola[i] = 0.0f;
}

}  // namespace n60::stft

#endif
