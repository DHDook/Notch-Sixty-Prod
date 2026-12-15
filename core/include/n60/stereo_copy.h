#ifndef N60_STEREO_COPY_H
#define N60_STEREO_COPY_H

/* Interleave, deinterleave and strided copies for the Core Audio bridges (E20 S11 part 2, G48). The bridges moved samples
 * between a driver buffer (any stride), the capture ring (interleaved L,R pairs) and the planar graph blocks one frame at a
 * time; these kernels do each move as one pass on the portable SIMD layer (core/src/simd/simd.hpp), with a plain copy when
 * the source is already a pair-interleaved buffer. Pure copies: the result is bit-identical to the scalar loop at every
 * length (NaN and Inf pass through untouched), in the SIMD and the fallback build. Gain, clip and metering are not here:
 * the core host (n60/host.h) applies master, transition and startup gain to the whole chunk before the bridge writes it.
 * Allocation: none. Synchronisation: none. Latency: none. Rate and channels: any. Reset: stateless.
 * Buffers must not overlap, except that nothing here reads what it writes. Strides count floats, not bytes. */
#include <stddef.h>
#include <stdint.h>

#include "n60/host.h"

#ifdef __cplusplus
extern "C" {
#endif

/* src holds `frames` interleaved L,R pairs; writes left[i] = src[2i], right[i] = src[2i + 1]. */
void n60_deinterleave_stereo(const float * src, uint32_t frames, float * left, float * right) N60_HOST_EFFECTS;

/* Inverse: dst[2i] = left[i], dst[2i + 1] = right[i]. */
void n60_interleave_stereo(const float * left, const float * right, uint32_t frames, float * dst) N60_HOST_EFFECTS;

/* Driver buffer to interleaved pairs: dst[2i] = left[i * leftStride], dst[2i + 1] = right[i * rightStride]. When the two
 * channels are the pairs of one buffer (strides 2, right = left + 1) this is a single memcpy. */
void n60_gather_stereo_frames(const float * left, uint32_t leftStride, const float * right, uint32_t rightStride,
                              uint32_t frames, float * dst) N60_HOST_EFFECTS;

/* Planar to driver buffer: outLeft[i * leftStride] = left[i], outRight[i * rightStride] = right[i]. When the outputs are
 * the pairs of one buffer (strides 2, outRight = outLeft + 1) this is n60_interleave_stereo. */
void n60_scatter_stereo_planar(const float * left, const float * right, uint32_t frames, float * outLeft,
                               uint32_t leftStride, float * outRight, uint32_t rightStride) N60_HOST_EFFECTS;

/* `frames` interleaved frames of `channels` samples to planes: planes[c * planeStride + i] = src[i * channels + c]. The
 * stereo case uses n60_deinterleave_stereo. */
void n60_deinterleave_channels(const float * src, uint32_t channels, uint32_t frames, float * planes, size_t planeStride) N60_HOST_EFFECTS;

#ifdef __cplusplus
}
#endif
#endif
