// Interleave and deinterleave kernels for the bridges (E20 S11 part 2, G48). See n60/stereo_copy.h.
#include "n60/stereo_copy.h"

#include <cstring>

#include "simd/simd.hpp"

using namespace n60::simd;

extern "C" {

void n60_deinterleave_stereo(const float * src, uint32_t frames, float * left, float * right) N60_HOST_EFFECTS {
    uint32_t i = 0;
    for (; i + 4 <= frames; i += 4) {
        const f32x4 a = load4(src + 2u * i);
        const f32x4 b = load4(src + 2u * i + 4u);
        store4(left + i, evens(a, b));
        store4(right + i, odds(a, b));
    }
    for (; i < frames; ++i) {
        left[i] = src[2u * i];
        right[i] = src[2u * i + 1u];
    }
}

void n60_interleave_stereo(const float * left, const float * right, uint32_t frames, float * dst) N60_HOST_EFFECTS {
    uint32_t i = 0;
    for (; i + 4 <= frames; i += 4) {
        const f32x4 l = load4(left + i);
        const f32x4 r = load4(right + i);
        store4(dst + 2u * i, zipLo(l, r));
        store4(dst + 2u * i + 4u, zipHi(l, r));
    }
    for (; i < frames; ++i) {
        dst[2u * i] = left[i];
        dst[2u * i + 1u] = right[i];
    }
}

void n60_gather_stereo_frames(const float * left, uint32_t leftStride, const float * right, uint32_t rightStride,
                              uint32_t frames, float * dst) N60_HOST_EFFECTS {
    if (frames == 0u) return;
    if (leftStride == 2u && rightStride == 2u && right == left + 1) {
        std::memcpy(dst, left, size_t(frames) * 2u * sizeof(float));
        return;
    }
    if (leftStride == 1u && rightStride == 1u) {
        n60_interleave_stereo(left, right, frames, dst);
        return;
    }
    for (uint32_t i = 0; i < frames; ++i) {
        dst[2u * i] = left[size_t(i) * leftStride];
        dst[2u * i + 1u] = right[size_t(i) * rightStride];
    }
}

void n60_scatter_stereo_planar(const float * left, const float * right, uint32_t frames, float * outLeft,
                               uint32_t leftStride, float * outRight, uint32_t rightStride) N60_HOST_EFFECTS {
    if (frames == 0u) return;
    if (leftStride == 2u && rightStride == 2u && outRight == outLeft + 1) {
        n60_interleave_stereo(left, right, frames, outLeft);
        return;
    }
    if (leftStride == 1u && rightStride == 1u) {
        std::memcpy(outLeft, left, size_t(frames) * sizeof(float));
        std::memcpy(outRight, right, size_t(frames) * sizeof(float));
        return;
    }
    for (uint32_t i = 0; i < frames; ++i) {
        outLeft[size_t(i) * leftStride] = left[i];
        outRight[size_t(i) * rightStride] = right[i];
    }
}

void n60_deinterleave_channels(const float * src, uint32_t channels, uint32_t frames, float * planes, size_t planeStride) N60_HOST_EFFECTS {
    if (channels == 0u || frames == 0u) return;
    if (channels == 2u) {
        n60_deinterleave_stereo(src, frames, planes, planes + planeStride);
        return;
    }
    // Frame-major reads (sequential in src), channel-major writes: each plane is written in order.
    for (uint32_t c = 0; c < channels; ++c) {
        float * plane = planes + size_t(c) * planeStride;
        const float * s = src + c;
        for (uint32_t i = 0; i < frames; ++i) plane[i] = s[size_t(i) * channels];
    }
}

}  // extern "C"
