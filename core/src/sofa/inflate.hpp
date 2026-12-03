#pragma once
// E21 S12 G66a: in-house DEFLATE (RFC 1951) and zlib (RFC 1950) decoder for the portable SOFA reader. Written from the RFCs.
// Control thread only, never called from an audio callback. Allocation: none (all state is on the stack; the caller owns the
// output buffer). Untrusted input: every read is bounds checked, output is capped by the caller's capacity (so a compression
// bomb cannot grow memory), there is no recursion, and no code path throws. Deterministic.

#include <cstddef>
#include <cstdint>

namespace n60::sofa {

enum class InflateStatus {
    Ok = 0,
    Truncated,       // the input ended before the stream did
    Corrupt,         // an invalid block, code, distance or header
    OutputOverflow,  // the stream expands beyond the caller's capacity
    Unsupported,     // zlib preset dictionary
    BadChecksum,     // zlib Adler-32 trailer does not match
};

// Raw DEFLATE stream (RFC 1951). On Ok, *outSize is the inflated length and *consumed the input bytes used (when non-null).
InflateStatus inflateRaw(const uint8_t *in, size_t inSize, uint8_t *out, size_t outCapacity, size_t *outSize, size_t *consumed);

// zlib stream (RFC 1950): two-byte header, DEFLATE data, big-endian Adler-32 of the output. Trailing bytes are ignored.
InflateStatus zlibInflate(const uint8_t *in, size_t inSize, uint8_t *out, size_t outCapacity, size_t *outSize);

uint32_t adler32(const uint8_t *data, size_t size);

}  // namespace n60::sofa
