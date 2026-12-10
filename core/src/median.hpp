// E38 S17: allocation-free medians for the I7b separator (docs/epics/E38.md design note I7b, point 1).
//  - medianFixed<N>: the median of a small odd number of values (the horizontal median over 5 or 7 frames).
//  - slidingMedian: the vertical median over a window of 2h + 1 bins, for any slice of the output, with edge replication
//    (the window reads in[clamp(k + j)]). One sorted window in caller memory; each step removes one value and inserts one.
// Values must be finite (NaN has no order); the separator feeds it magnitudes of sanitised input.
//
// Realtime documentation (docs/REALTIME_RULES.md):
//  - allocation: none. The sliding median uses a caller-provided scratch of 2h + 1 floats.
//  - synchronisation: none; pure functions of their arguments.
//  - latency: 0 (whole buffer). Sample rate and channels: not applicable. Reset: stateless.
//  - cost: medianFixed O(N^2) on at most 7 values; slidingMedian O(h) per output bin.
#ifndef N60_CORE_MEDIAN_HPP
#define N60_CORE_MEDIAN_HPP

#include <cstdint>

#include "platform/rt.hpp"

namespace n60 {

// Median of N values (N odd, small: it is an insertion sort on a copy).
template <uint32_t N>
inline float medianFixed(const float *v) N60_RT_NONBLOCKING {
    static_assert(N % 2 == 1 && N >= 3, "an odd count");
    float s[N];
    for (uint32_t i = 0; i < N; ++i) {
        float x = v[i];
        uint32_t j = i;
        while (j > 0 && s[j - 1] > x) {
            s[j] = s[j - 1];
            --j;
        }
        s[j] = x;
    }
    return s[N / 2];
}

// out[k] = median of in[clamp(k - halfWidth)] .. in[clamp(k + halfWidth)] for k in [k0, k1), k1 <= count, where clamp pins
// an index to [0, count - 1]. `window` holds 2 * halfWidth + 1 floats of scratch. Any slice gives the same values as the
// whole range (the window is rebuilt at k0).
inline void slidingMedian(const float *in, uint32_t count, uint32_t halfWidth, uint32_t k0, uint32_t k1, float *out,
                          float *window) N60_RT_NONBLOCKING {
    if (count == 0 || k0 >= k1) return;
    const uint32_t w = 2 * halfWidth + 1;
    const int64_t last = static_cast<int64_t>(count) - 1;
    auto at = [&](int64_t i) { return in[i < 0 ? 0 : (i > last ? last : i)]; };
    for (uint32_t j = 0; j < w; ++j) {
        const float x = at(static_cast<int64_t>(k0) - halfWidth + j);
        uint32_t p = j;
        while (p > 0 && window[p - 1] > x) {
            window[p] = window[p - 1];
            --p;
        }
        window[p] = x;
    }
    out[k0] = window[halfWidth];
    for (uint32_t k = k0 + 1; k < k1; ++k) {
        const float gone = at(static_cast<int64_t>(k) - 1 - halfWidth);
        const float add = at(static_cast<int64_t>(k) + halfWidth);
        // Find `gone` (it is in the window), then move it to where `add` belongs by shifting the values between.
        uint32_t lo = 0, hi = w;
        while (lo < hi) {
            const uint32_t mid = (lo + hi) / 2;
            if (window[mid] < gone) lo = mid + 1;
            else hi = mid;
        }
        uint32_t r = lo < w ? lo : w - 1;
        if (add >= gone) {
            while (r + 1 < w && window[r + 1] < add) {
                window[r] = window[r + 1];
                ++r;
            }
        } else {
            while (r > 0 && window[r - 1] > add) {
                window[r] = window[r - 1];
                --r;
            }
        }
        window[r] = add;
        out[k] = window[halfWidth];
    }
}

}  // namespace n60

#endif
