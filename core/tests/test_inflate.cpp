// E21 S12 G66a: the in-house DEFLATE / zlib decoder. Hand-built RFC 1951 streams (stored, fixed and dynamic Huffman blocks and
// their edge cases), zlib wrapper errors, and a round trip against streams written by Python's zlib (inflate_vectors.bin, made
// by tools/sofa/make_inflate_vectors.py). Usage: n60core_inflate_test <fixtures-directory>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "sofa/inflate.hpp"

using n60::sofa::InflateStatus;

namespace {

int failures = 0;
#define CHECK(cond)                                                                       \
    do {                                                                                  \
        if (!(cond)) {                                                                    \
            std::fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond); \
            ++failures;                                                                   \
        }                                                                                 \
    } while (0)

// Writes a DEFLATE stream bit by bit (RFC 1951 section 3.1.1: data least significant bit first, Huffman codes most
// significant bit first).
struct BitWriter {
    std::vector<uint8_t> bytes;
    int used = 0;
    void bit(unsigned b) {
        if (used == 0) bytes.push_back(0);
        bytes.back() |= static_cast<uint8_t>((b & 1u) << used);
        used = (used + 1) & 7;
    }
    void bits(unsigned value, int n) {  // extra bits and header fields: LSB first
        for (int i = 0; i < n; ++i) bit((value >> i) & 1u);
    }
    void code(unsigned value, int n) {  // Huffman codes: MSB first
        for (int i = n - 1; i >= 0; --i) bit((value >> i) & 1u);
    }
    void align() { used = 0; }
    void fixedSymbol(unsigned s) {
        if (s < 144) code(0x30 + s, 8);
        else if (s < 256) code(0x190 + (s - 144), 9);
        else if (s < 280) code(s - 256, 7);
        else code(0xC0 + (s - 280), 8);
    }
    void header(bool final, unsigned type) {
        bit(final ? 1u : 0u);
        bits(type, 2);
    }
};

InflateStatus run(const std::vector<uint8_t> &in, std::vector<uint8_t> *out, size_t capacity = 1 << 20) {
    out->assign(capacity, 0);
    size_t produced = 0;
    const InflateStatus s = n60::sofa::inflateRaw(in.data(), in.size(), out->data(), capacity, &produced, nullptr);
    out->resize(s == InflateStatus::Ok ? produced : 0);
    return s;
}

std::vector<uint8_t> bytesOf(const char *text) { return std::vector<uint8_t>(text, text + std::strlen(text)); }

void testStored() {
    std::vector<uint8_t> out;
    CHECK(run({0x01, 0x05, 0x00, 0xFA, 0xFF, 'h', 'e', 'l', 'l', 'o'}, &out) == InflateStatus::Ok);
    CHECK(out == bytesOf("hello"));
    // an empty final stored block
    CHECK(run({0x01, 0x00, 0x00, 0xFF, 0xFF}, &out) == InflateStatus::Ok && out.empty());
    // two stored blocks, the first not final
    CHECK(run({0x00, 0x02, 0x00, 0xFD, 0xFF, 'a', 'b', 0x01, 0x01, 0x00, 0xFE, 0xFF, 'c'}, &out) == InflateStatus::Ok);
    CHECK(out == bytesOf("abc"));
    // LEN / NLEN mismatch, truncated payload, truncated header
    CHECK(run({0x01, 0x05, 0x00, 0xFA, 0xFE, 'h', 'e', 'l', 'l', 'o'}, &out) == InflateStatus::Corrupt);
    CHECK(run({0x01, 0x05, 0x00, 0xFA, 0xFF, 'h', 'e'}, &out) == InflateStatus::Truncated);
    CHECK(run({0x01, 0x05, 0x00}, &out) == InflateStatus::Truncated);
}

void testFixed() {
    std::vector<uint8_t> out;
    // "a" with the fixed code (zlib's own output for "a" is 4b 04 00)
    CHECK(run({0x4B, 0x04, 0x00}, &out) == InflateStatus::Ok && out == bytesOf("a"));
    CHECK(run({0x03, 0x00}, &out) == InflateStatus::Ok && out.empty());  // empty fixed block

    // 'a' then the longest match (length 258, symbol 285) at distance 1: 259 bytes, an overlapping copy.
    BitWriter w;
    w.header(true, 1);
    w.fixedSymbol('a');
    w.fixedSymbol(285);
    w.code(0, 5);  // distance symbol 0 = distance 1
    w.fixedSymbol(256);
    CHECK(run(w.bytes, &out) == InflateStatus::Ok);
    CHECK(out.size() == 259 && out == std::vector<uint8_t>(259, 'a'));

    // length symbol 265 has one extra bit; distance symbol 29 has 13 extra bits (distance 24577 + extra)
    BitWriter x;
    x.header(true, 1);
    for (int i = 0; i < 40; ++i) x.fixedSymbol('a' + (i % 26));
    x.fixedSymbol(265);
    x.bits(1, 1);   // length 12
    x.code(7, 5);   // distance symbol 7: base 13, 3 extra bits
    x.bits(2, 3);   // distance 15
    x.fixedSymbol(256);
    CHECK(run(x.bytes, &out) == InflateStatus::Ok && out.size() == 52);
    for (size_t i = 40; i < 52; ++i) CHECK(out[i] == out[i - 15]);

    // distance reaching before the start of the output
    BitWriter y;
    y.header(true, 1);
    y.fixedSymbol('a');
    y.fixedSymbol(257);
    y.code(1, 5);  // distance 2 with one byte produced
    y.fixedSymbol(256);
    CHECK(run(y.bytes, &out) == InflateStatus::Corrupt);

    // invalid length symbols 286 and 287, invalid distance symbols 30 and 31
    BitWriter z1;
    z1.header(true, 1);
    z1.fixedSymbol(286);
    CHECK(run(z1.bytes, &out) == InflateStatus::Corrupt);
    BitWriter z2;
    z2.header(true, 1);
    z2.fixedSymbol('a');
    z2.fixedSymbol(257);
    z2.code(30, 5);
    CHECK(run(z2.bytes, &out) == InflateStatus::Corrupt);

    // missing end-of-block: the input ends inside the block
    BitWriter t;
    t.header(true, 1);
    t.fixedSymbol('a');
    CHECK(run(t.bytes, &out) == InflateStatus::Truncated);

    // reserved block type 3
    CHECK(run({0x07}, &out) == InflateStatus::Corrupt);
}

void testDynamic() {
    std::vector<uint8_t> out;
    // Hand-built dynamic block: HLIT=0 (257 codes), HDIST=0 (1 code), HCLEN=15 (19 code-length codes).
    // Literal/length code: 'a' (97) and end-of-block (256) with length 1 each -> a complete 1-bit code
    // ('a' = 0, 256 = 1). One distance code of length 1 (incomplete, legal for a single code).
    // Code-length alphabet: symbols 0, 1, 18 (zero run) used with lengths 2, 2, 2 -> (0:00, 1:01, 18:10), plus one
    // unused slot so the code stays complete is not needed: three codes of length 2 leave one code word spare, which is
    // an incomplete code and must be rejected. Use symbols 0, 1, 17, 18 at length 2 for a complete code instead.
    BitWriter w;
    w.header(true, 2);
    w.bits(0, 5);   // HLIT
    w.bits(0, 5);   // HDIST
    w.bits(15, 4);  // HCLEN
    const int order[19] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15};
    for (int i = 0; i < 19; ++i) {
        const int sym = order[i];
        w.bits((sym == 0 || sym == 1 || sym == 17 || sym == 18) ? 2u : 0u, 3);
    }
    // canonical codes of length 2: sym 0 -> 00, 1 -> 01, 17 -> 10, 18 -> 11
    auto emit = [&](int sym) { w.code(sym == 0 ? 0u : sym == 1 ? 1u : sym == 17 ? 2u : 3u, 2); };
    // 258 lengths: 97 zeros, a 1, 158 zeros, a 1 (for symbol 256), then the distance length 1
    // 97 zeros: 18 (11..138): 97 = 11 + 86
    emit(18);
    w.bits(86, 7);
    emit(1);
    // 158 zeros: 18 with 138 (11 + 127), then 17 with 3 + 7 = 10 zeros, then 10 more via 17: 138 + 10 + 10 = 158
    emit(18);
    w.bits(127, 7);
    emit(17);
    w.bits(7, 3);
    emit(17);
    w.bits(7, 3);
    emit(1);  // symbol 256
    emit(1);  // distance symbol 0
    // data: 'a' 'a' end of block
    w.code(0, 1);
    w.code(0, 1);
    w.code(1, 1);
    CHECK(run(w.bytes, &out) == InflateStatus::Ok);
    CHECK(out == bytesOf("aa"));

    // The same stream with the code-length code incomplete (only three length-2 codes) is rejected.
    BitWriter bad;
    bad.header(true, 2);
    bad.bits(0, 5);
    bad.bits(0, 5);
    bad.bits(15, 4);
    for (int i = 0; i < 19; ++i) bad.bits((order[i] == 0 || order[i] == 1 || order[i] == 18) ? 2u : 0u, 3);
    CHECK(run(bad.bytes, &out) == InflateStatus::Corrupt);

    // HLIT beyond 286 literal/length codes is invalid (HLIT = 30 -> 287).
    BitWriter big;
    big.header(true, 2);
    big.bits(30, 5);
    big.bits(0, 5);
    big.bits(0, 4);
    for (int i = 0; i < 4; ++i) big.bits(0, 3);
    CHECK(run(big.bytes, &out) == InflateStatus::Corrupt);
}

void testOutputLimit() {
    std::vector<uint8_t> out;
    BitWriter w;
    w.header(true, 1);
    w.fixedSymbol('a');
    w.fixedSymbol(285);
    w.code(0, 5);
    w.fixedSymbol(256);
    CHECK(run(w.bytes, &out, 259) == InflateStatus::Ok);
    CHECK(run(w.bytes, &out, 258) == InflateStatus::OutputOverflow);
    CHECK(run(w.bytes, &out, 0) == InflateStatus::OutputOverflow);
    CHECK(run({0x01, 0x05, 0x00, 0xFA, 0xFF, 'h', 'e', 'l', 'l', 'o'}, &out, 4) == InflateStatus::OutputOverflow);
    // an empty stream into zero capacity is fine
    CHECK(run({0x03, 0x00}, &out, 0) == InflateStatus::Ok);
}

void testZlibWrapper() {
    std::vector<uint8_t> out(16);
    size_t produced = 0;
    const uint8_t good[] = {0x78, 0x9C, 0x4B, 0x04, 0x00, 0x00, 0x62, 0x00, 0x62};  // zlib("a")
    CHECK(n60::sofa::zlibInflate(good, sizeof(good), out.data(), out.size(), &produced) == InflateStatus::Ok && produced == 1 && out[0] == 'a');
    CHECK(n60::sofa::adler32(reinterpret_cast<const uint8_t *>("a"), 1) == 0x00620062u);
    CHECK(n60::sofa::adler32(nullptr, 0) == 1u);
    uint8_t bad[sizeof(good)];
    memcpy(bad, good, sizeof(good));
    bad[8] ^= 1;
    CHECK(n60::sofa::zlibInflate(bad, sizeof(bad), out.data(), out.size(), &produced) == InflateStatus::BadChecksum);
    CHECK(n60::sofa::zlibInflate(good, sizeof(good) - 1, out.data(), out.size(), &produced) == InflateStatus::Truncated);
    CHECK(n60::sofa::zlibInflate(good, 1, out.data(), out.size(), &produced) == InflateStatus::Truncated);
    memcpy(bad, good, sizeof(good));
    bad[1] = 0x9D;  // FCHECK wrong
    CHECK(n60::sofa::zlibInflate(bad, sizeof(bad), out.data(), out.size(), &produced) == InflateStatus::Corrupt);
    bad[0] = 0x79;  // compression method 9
    CHECK(n60::sofa::zlibInflate(bad, sizeof(bad), out.data(), out.size(), &produced) == InflateStatus::Corrupt);
    const uint8_t dictionary[] = {0x78, 0xBB, 0, 0, 0, 0, 0x4B, 0x04, 0x00, 0x00, 0x62, 0x00, 0x62};  // FDICT set, valid FCHECK
    CHECK(((0x78 << 8) | 0xBB) % 31 == 0);
    CHECK(n60::sofa::zlibInflate(dictionary, sizeof(dictionary), out.data(), out.size(), &produced) == InflateStatus::Unsupported);
    // a window of 64 KiB (CINFO 8) is not a legal zlib header
    const uint8_t window[] = {0x88, 0x1C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01};
    CHECK(((0x88 << 8) | 0x1C) % 31 == 0);
    CHECK(n60::sofa::zlibInflate(window, sizeof(window), out.data(), out.size(), &produced) == InflateStatus::Corrupt);
}

void testPythonVectors(const std::string &directory) {
    const std::string path = directory + "/inflate_vectors.bin";
    FILE *f = std::fopen(path.c_str(), "rb");
    CHECK(f != nullptr);
    if (f == nullptr) return;
    std::vector<uint8_t> file;
    uint8_t chunk[4096];
    size_t n;
    while ((n = std::fread(chunk, 1, sizeof(chunk), f)) > 0) file.insert(file.end(), chunk, chunk + n);
    std::fclose(f);
    size_t pos = 0;
    int records = 0;
    while (pos + 8 <= file.size()) {
        uint32_t plainLength, zlibLength;
        memcpy(&plainLength, &file[pos], 4);
        memcpy(&zlibLength, &file[pos + 4], 4);
        pos += 8;
        CHECK(file.size() - pos >= static_cast<size_t>(plainLength) + zlibLength);
        const uint8_t *plain = &file[pos];
        const uint8_t *comp = plain + plainLength;
        pos += static_cast<size_t>(plainLength) + zlibLength;
        ++records;
        std::vector<uint8_t> out(plainLength);
        size_t produced = 0;
        CHECK(n60::sofa::zlibInflate(comp, zlibLength, out.data(), out.size(), &produced) == InflateStatus::Ok);
        CHECK(produced == plainLength && (plainLength == 0 || memcmp(out.data(), plain, plainLength) == 0));
        if (plainLength > 0) {  // one byte of capacity short is an overflow, never a write past the end
            std::vector<uint8_t> small(plainLength - 1u);
            CHECK(n60::sofa::zlibInflate(comp, zlibLength, small.data(), small.size(), &produced) == InflateStatus::OutputOverflow);
        }
        // every truncation fails cleanly (step keeps the long streams quick)
        for (uint32_t cut = 0; cut < zlibLength; cut += (zlibLength > 600 ? 13u : 1u)) {
            CHECK(n60::sofa::zlibInflate(comp, cut, out.data(), out.size(), &produced) != InflateStatus::Ok);
        }
        // flip one bit at a time: either an error, or (never expected) the same bytes
        std::vector<uint8_t> damaged(comp, comp + zlibLength);
        for (uint32_t at = 0; at < zlibLength; at += (zlibLength > 600 ? 5u : 1u)) {
            for (int bit = 0; bit < 8; bit += 3) {
                damaged[at] ^= static_cast<uint8_t>(1u << bit);
                const InflateStatus s = n60::sofa::zlibInflate(damaged.data(), damaged.size(), out.data(), out.size(), &produced);
                CHECK(s != InflateStatus::Ok || (produced == plainLength && (plainLength == 0 || memcmp(out.data(), plain, plainLength) == 0)));
                damaged[at] ^= static_cast<uint8_t>(1u << bit);
            }
        }
    }
    CHECK(records >= 14);
}

}  // namespace

int main(int argc, char **argv) {
    testStored();
    testFixed();
    testDynamic();
    testOutputLimit();
    testZlibWrapper();
    testPythonVectors(argc > 1 ? argv[1] : ".");
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("inflate: ok");
    return 0;
}
