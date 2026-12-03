#!/usr/bin/env python3
"""Writes core/tests/fixtures/sofa/inflate_vectors.bin: zlib streams produced by Python's zlib (the reference implementation
of RFC 1950/1951) together with the plain data, for the inflate round-trip test (E21 S12 G66a). All plain data is synthesised
here (a seeded generator and fixed text), no third-party content.
Record: u32 plainLength, u32 zlibLength (little endian), plain bytes, zlib bytes. Run from the repository root.
"""
import os
import struct
import sys
import zlib


def lcg(seed, n):
    out = bytearray()
    x = seed
    for _ in range(n):
        x = (x * 1664525 + 1013904223) & 0xFFFFFFFF
        out.append(x >> 24)
    return bytes(out)


TEXT = (b"The quick brown fox jumps over the lazy dog. " * 40 + b"Pack my box with five dozen liquor jugs. " * 25 +
        b"HRTF AES69 SOFA measurement 0123456789 " * 30)

CASES = []
for level in (0, 1, 6, 9):
    CASES.append((TEXT, level, zlib.Z_DEFAULT_STRATEGY))
CASES += [
    (b"", 6, zlib.Z_DEFAULT_STRATEGY),
    (b"a", 9, zlib.Z_DEFAULT_STRATEGY),
    (b"\x00" * 20000, 9, zlib.Z_DEFAULT_STRATEGY),            # long overlapping matches (distance 1, length 258)
    (b"abc" * 2000, 6, zlib.Z_DEFAULT_STRATEGY),               # overlapping matches, distance 3
    (lcg(7, 2000), 6, zlib.Z_DEFAULT_STRATEGY),                # incompressible: stored blocks
    (lcg(11, 2500), 1, zlib.Z_DEFAULT_STRATEGY),
    (TEXT, 9, zlib.Z_FIXED),                                   # fixed Huffman blocks
    (TEXT, 9, zlib.Z_HUFFMAN_ONLY),
    (bytes(range(256)) * 20, 6, zlib.Z_RLE),
    (lcg(3, 2000) + b"\x00" * 31000 + lcg(3, 2000) + TEXT, 9, zlib.Z_DEFAULT_STRATEGY),  # a match at a distance near the 32 KiB window
]

if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join("core", "tests", "fixtures", "sofa", "inflate_vectors.bin")
    with open(out, "wb") as f:
        for plain, level, strategy in CASES:
            c = zlib.compressobj(level, zlib.DEFLATED, 15, 9, strategy)
            comp = c.compress(plain) + c.flush()
            f.write(struct.pack("<II", len(plain), len(comp)) + plain + comp)
