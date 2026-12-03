#include "inflate.hpp"

#include <cstring>

namespace n60::sofa {
namespace {

constexpr int kMaxBits = 15;
constexpr int kMaxLitLen = 288;
constexpr int kMaxDist = 32;

struct BitReader {
    const uint8_t *data;
    size_t size;
    size_t pos = 0;
    uint32_t buffer = 0;
    int count = 0;

    // Reads n (0..16) bits, least significant first.
    bool bits(int n, uint32_t *value) {
        while (count < n) {
            if (pos >= size) return false;
            buffer |= static_cast<uint32_t>(data[pos++]) << count;
            count += 8;
        }
        *value = buffer & ((1u << n) - 1u);
        buffer >>= n;
        count -= n;
        return true;
    }
    void alignToByte() {
        buffer = 0;  // refills are byte-wise and only until n bits are present, so fewer than 8 bits can be pending
        count = 0;
    }
};

// Canonical Huffman code (RFC 1951 section 3.2.2): counts per length, symbols in code order.
struct Huffman {
    uint16_t count[kMaxBits + 1];
    uint16_t symbol[kMaxLitLen];
};

// Returns 0 for a complete code, a positive number of unused codes for an incomplete one, negative if over-subscribed.
int buildHuffman(Huffman &h, const uint8_t *lengths, int n) {
    for (int i = 0; i <= kMaxBits; ++i) h.count[i] = 0;
    for (int i = 0; i < n; ++i) ++h.count[lengths[i]];
    h.count[0] = 0;
    int left = 1;
    for (int len = 1; len <= kMaxBits; ++len) {
        left <<= 1;
        left -= h.count[len];
        if (left < 0) return left;
    }
    uint16_t offsets[kMaxBits + 2];
    offsets[1] = 0;
    for (int len = 1; len <= kMaxBits; ++len) offsets[len + 1] = static_cast<uint16_t>(offsets[len] + h.count[len]);
    for (int i = 0; i < n; ++i) {
        if (lengths[i] != 0) h.symbol[offsets[lengths[i]]++] = static_cast<uint16_t>(i);
    }
    return left;
}

// Decodes one symbol; -1 when the input ends, -2 for a code that is not in the table.
int decodeSymbol(BitReader &br, const Huffman &h) {
    int code = 0, first = 0, index = 0;
    for (int len = 1; len <= kMaxBits; ++len) {
        uint32_t bit;
        if (!br.bits(1, &bit)) return -1;
        code |= static_cast<int>(bit);
        const int count = h.count[len];
        if (code - count < first) return h.symbol[index + (code - first)];
        index += count;
        first += count;
        first <<= 1;
        code <<= 1;
    }
    return -2;
}

constexpr uint16_t kLengthBase[29] = {3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258};
constexpr uint8_t kLengthExtra[29] = {0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0};
constexpr uint16_t kDistBase[30] = {1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577};
constexpr uint8_t kDistExtra[30] = {0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13};
constexpr uint8_t kCodeLengthOrder[19] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15};

InflateStatus fromDecode(int symbol) { return symbol == -1 ? InflateStatus::Truncated : InflateStatus::Corrupt; }

InflateStatus codes(BitReader &br, const Huffman &lit, const Huffman &dist, uint8_t *out, size_t cap, size_t &produced) {
    for (;;) {
        const int symbol = decodeSymbol(br, lit);
        if (symbol < 0) return fromDecode(symbol);
        if (symbol < 256) {
            if (produced >= cap) return InflateStatus::OutputOverflow;
            out[produced++] = static_cast<uint8_t>(symbol);
            continue;
        }
        if (symbol == 256) return InflateStatus::Ok;
        const int lengthIndex = symbol - 257;
        if (lengthIndex >= 29) return InflateStatus::Corrupt;
        uint32_t extra = 0;
        if (!br.bits(kLengthExtra[lengthIndex], &extra)) return InflateStatus::Truncated;
        const size_t length = kLengthBase[lengthIndex] + extra;
        const int distSymbol = decodeSymbol(br, dist);
        if (distSymbol < 0) return fromDecode(distSymbol);
        if (distSymbol >= 30) return InflateStatus::Corrupt;
        if (!br.bits(kDistExtra[distSymbol], &extra)) return InflateStatus::Truncated;
        const size_t distance = kDistBase[distSymbol] + extra;
        if (distance > produced) return InflateStatus::Corrupt;
        if (length > cap - produced) return InflateStatus::OutputOverflow;
        for (size_t i = 0; i < length; ++i, ++produced) out[produced] = out[produced - distance];  // may overlap: byte order matters
    }
}

InflateStatus storedBlock(BitReader &br, uint8_t *out, size_t cap, size_t &produced) {
    br.alignToByte();
    if (br.size - br.pos < 4) return InflateStatus::Truncated;
    const uint32_t len = br.data[br.pos] | (static_cast<uint32_t>(br.data[br.pos + 1]) << 8);
    const uint32_t nlen = br.data[br.pos + 2] | (static_cast<uint32_t>(br.data[br.pos + 3]) << 8);
    br.pos += 4;
    if ((len ^ 0xFFFFu) != nlen) return InflateStatus::Corrupt;
    if (br.size - br.pos < len) return InflateStatus::Truncated;
    if (len > cap - produced) return InflateStatus::OutputOverflow;
    if (len != 0u) memcpy(out + produced, br.data + br.pos, len);
    br.pos += len;
    produced += len;
    return InflateStatus::Ok;
}

InflateStatus fixedBlock(BitReader &br, uint8_t *out, size_t cap, size_t &produced) {
    uint8_t lengths[kMaxLitLen];
    int i = 0;
    for (; i < 144; ++i) lengths[i] = 8;
    for (; i < 256; ++i) lengths[i] = 9;
    for (; i < 280; ++i) lengths[i] = 7;
    for (; i < 288; ++i) lengths[i] = 8;
    Huffman lit, dist;
    buildHuffman(lit, lengths, 288);
    for (int d = 0; d < kMaxDist; ++d) lengths[d] = 5;
    buildHuffman(dist, lengths, kMaxDist);
    return codes(br, lit, dist, out, cap, produced);
}

InflateStatus dynamicBlock(BitReader &br, uint8_t *out, size_t cap, size_t &produced) {
    uint32_t hlit, hdist, hclen;
    if (!br.bits(5, &hlit) || !br.bits(5, &hdist) || !br.bits(4, &hclen)) return InflateStatus::Truncated;
    const int nlen = static_cast<int>(hlit) + 257, ndist = static_cast<int>(hdist) + 1, ncode = static_cast<int>(hclen) + 4;
    if (nlen > 286 || ndist > 30) return InflateStatus::Corrupt;
    uint8_t lengths[kMaxLitLen + kMaxDist];
    memset(lengths, 0, sizeof(lengths));
    for (int i = 0; i < ncode; ++i) {
        uint32_t v;
        if (!br.bits(3, &v)) return InflateStatus::Truncated;
        lengths[kCodeLengthOrder[i]] = static_cast<uint8_t>(v);
    }
    Huffman lencode;
    if (buildHuffman(lencode, lengths, 19) != 0) return InflateStatus::Corrupt;  // the code-length code must be complete
    int index = 0;
    uint8_t all[kMaxLitLen + kMaxDist];
    while (index < nlen + ndist) {
        const int symbol = decodeSymbol(br, lencode);
        if (symbol < 0) return fromDecode(symbol);
        if (symbol < 16) {
            all[index++] = static_cast<uint8_t>(symbol);
            continue;
        }
        uint8_t previous = 0;
        uint32_t repeat = 0;
        if (symbol == 16) {
            if (index == 0) return InflateStatus::Corrupt;
            previous = all[index - 1];
            if (!br.bits(2, &repeat)) return InflateStatus::Truncated;
            repeat += 3;
        } else if (symbol == 17) {
            if (!br.bits(3, &repeat)) return InflateStatus::Truncated;
            repeat += 3;
        } else {
            if (!br.bits(7, &repeat)) return InflateStatus::Truncated;
            repeat += 11;
        }
        if (index + static_cast<int>(repeat) > nlen + ndist) return InflateStatus::Corrupt;
        while (repeat-- != 0u) all[index++] = previous;
    }
    if (all[256] == 0) return InflateStatus::Corrupt;  // no end-of-block code
    Huffman lit, dist;
    const int litState = buildHuffman(lit, all, nlen);
    if (litState < 0) return InflateStatus::Corrupt;
    if (litState > 0) {
        int used = 0;  // an incomplete literal/length code is legal only when it has a single code
        for (int i = 0; i < nlen; ++i) used += all[i] != 0;
        if (used != 1) return InflateStatus::Corrupt;
    }
    const int distState = buildHuffman(dist, all + nlen, ndist);
    if (distState < 0) return InflateStatus::Corrupt;
    if (distState > 0) {
        int used = 0;
        for (int i = 0; i < ndist; ++i) used += all[nlen + i] != 0;
        if (used > 1) return InflateStatus::Corrupt;  // zero used codes (literals only) or exactly one is accepted
    }
    return codes(br, lit, dist, out, cap, produced);
}

}  // namespace

InflateStatus inflateRaw(const uint8_t *in, size_t inSize, uint8_t *out, size_t outCapacity, size_t *outSize, size_t *consumed) {
    if ((in == nullptr && inSize != 0u) || (out == nullptr && outCapacity != 0u) || outSize == nullptr) return InflateStatus::Corrupt;
    BitReader br{in, inSize};
    size_t produced = 0;
    uint32_t final = 0;
    do {
        uint32_t type;
        if (!br.bits(1, &final) || !br.bits(2, &type)) return InflateStatus::Truncated;
        InflateStatus s;
        switch (type) {
            case 0: s = storedBlock(br, out, outCapacity, produced); break;
            case 1: s = fixedBlock(br, out, outCapacity, produced); break;
            case 2: s = dynamicBlock(br, out, outCapacity, produced); break;
            default: return InflateStatus::Corrupt;
        }
        if (s != InflateStatus::Ok) return s;
    } while (final == 0u);
    *outSize = produced;
    if (consumed != nullptr) *consumed = br.pos;
    return InflateStatus::Ok;
}

uint32_t adler32(const uint8_t *data, size_t size) {
    uint32_t a = 1u, b = 0u;
    while (size != 0u) {
        const size_t block = size < 5552u ? size : 5552u;  // largest run before the sums can overflow 32 bits
        for (size_t i = 0; i < block; ++i) {
            a += data[i];
            b += a;
        }
        a %= 65521u;
        b %= 65521u;
        data += block;
        size -= block;
    }
    return (b << 16) | a;
}

InflateStatus zlibInflate(const uint8_t *in, size_t inSize, uint8_t *out, size_t outCapacity, size_t *outSize) {
    if (in == nullptr || inSize < 2u) return InflateStatus::Truncated;
    const unsigned cmf = in[0], flg = in[1];
    if ((cmf & 0x0Fu) != 8u || (cmf >> 4) > 7u || ((cmf << 8) | flg) % 31u != 0u) return InflateStatus::Corrupt;
    if ((flg & 0x20u) != 0u) return InflateStatus::Unsupported;
    size_t produced = 0, used = 0;
    const InflateStatus s = inflateRaw(in + 2, inSize - 2u, out, outCapacity, &produced, &used);
    if (s != InflateStatus::Ok) return s;
    const size_t trailer = 2u + used;
    if (inSize - trailer < 4u) return InflateStatus::Truncated;
    const uint32_t expected = (static_cast<uint32_t>(in[trailer]) << 24) | (static_cast<uint32_t>(in[trailer + 1]) << 16) |
                              (static_cast<uint32_t>(in[trailer + 2]) << 8) | in[trailer + 3];
    if (adler32(out, produced) != expected) return InflateStatus::BadChecksum;
    *outSize = produced;
    return InflateStatus::Ok;
}

}  // namespace n60::sofa
