#include "hdf5_reader.hpp"

#include <cstring>
#include <new>

#include "inflate.hpp"

namespace n60::hdf5 {
namespace {

constexpr uint16_t kMsgDataspace = 0x01, kMsgLinkInfo = 0x02, kMsgDatatype = 0x03, kMsgLink = 0x06, kMsgFill = 0x05, kMsgLayout = 0x08,
                   kMsgFilterPipeline = 0x0B, kMsgAttribute = 0x0C, kMsgContinuation = 0x10, kMsgSymbolTable = 0x11,
                   kMsgAttributeInfo = 0x15;
constexpr uint32_t kMaxHeaderChunks = 64;
constexpr uint32_t kMaxTreeDepth = 16;
constexpr uint32_t kMaxTreeNodes = 1u << 20;
constexpr uint64_t kMaxChunkBytes = 64ull << 20;
constexpr uint32_t kMaxNameBytes = 1u << 16;

uint64_t padTo8(uint64_t v) { return (v + 7u) & ~static_cast<uint64_t>(7u); }

// Reads `size` bytes as an unsigned integer in the stated byte order.
uint64_t loadUnsigned(const uint8_t *p, uint32_t size, bool bigEndian) {
    uint64_t v = 0;
    for (uint32_t i = 0; i < size; ++i) {
        const uint32_t byteIndex = bigEndian ? i : size - 1u - i;  // most significant first
        v = (v << 8) | p[byteIndex];
    }
    return v;
}

inline uint32_t rotl(uint32_t x, uint32_t k) { return (x << k) | (x >> (32u - k)); }

void convertRow(const uint8_t *src, const Datatype &type, uint64_t count, float *dst) {
    if (type.cls == 1) {
        if (type.size == 4u) {
            for (uint64_t i = 0; i < count; ++i, src += 4) {
                const uint32_t bits = static_cast<uint32_t>(loadUnsigned(src, 4, type.bigEndian));
                memcpy(&dst[i], &bits, 4);
            }
        } else {
            for (uint64_t i = 0; i < count; ++i, src += 8) {
                const uint64_t bits = loadUnsigned(src, 8, type.bigEndian);
                double d;
                memcpy(&d, &bits, 8);
                dst[i] = static_cast<float>(d);
            }
        }
        return;
    }
    for (uint64_t i = 0; i < count; ++i, src += type.size) {
        const uint64_t raw = loadUnsigned(src, type.size, type.bigEndian);
        if (type.isSigned) {
            const uint32_t shift = 64u - 8u * type.size;
            const int64_t v = static_cast<int64_t>(raw << shift) >> shift;  // sign extend
            dst[i] = static_cast<float>(v);
        } else {
            dst[i] = static_cast<float>(raw);
        }
    }
}

void unshuffle(const uint8_t *in, uint8_t *out, uint64_t bytes, uint32_t elementSize) {
    const uint64_t elements = bytes / elementSize;
    for (uint32_t b = 0; b < elementSize; ++b) {
        for (uint64_t i = 0; i < elements; ++i) out[i * elementSize + b] = in[b * elements + i];
    }
    const uint64_t done = elements * elementSize;
    if (done < bytes) memcpy(out + done, in + done, bytes - done);  // a partial trailing element is stored as is
}

}  // namespace

const char *StringAttributes::find(const char *name) const {
    for (uint32_t i = 0; i < count; ++i) {
        if (strcmp(arena.data() + entries[i].nameOffset, name) == 0) return arena.data() + entries[i].valueOffset;
    }
    return nullptr;
}

struct File::Attribute {
    uint64_t nameOffset = 0;
    uint32_t nameSize = 0;
    Datatype type;
    Dataspace space;
    uint64_t dataOffset = 0;
    uint64_t dataLength = 0;
};

struct File::ChunkContext {
    float *out = nullptr;
    uint64_t expectedChunks = 0;
    uint64_t seen = 0;
    uint64_t chunkBytes = 0;
    uint32_t nodeBudget = kMaxTreeNodes;
    NothrowArray<uint8_t> bufferA, bufferB;
};

bool File::read(uint64_t offset, uint32_t width, uint64_t *value) const {
    if (width == 0u || width > 8u || !in(offset, width)) return false;
    uint64_t v = 0;
    for (uint32_t i = 0; i < width; ++i) v |= static_cast<uint64_t>(data_[offset + i]) << (8u * i);
    *value = v;
    return true;
}

bool File::undefined(uint64_t address) const {
    const uint64_t all = offsetSize_ >= 8u ? ~0ull : ((1ull << (8u * offsetSize_)) - 1u);
    return address == all;
}

bool File::absolute(uint64_t address, uint64_t *result) const {
    if (undefined(address) || address > UINT64_MAX - base_) return false;
    const uint64_t a = address + base_;
    if (a >= size_) return false;
    *result = a;
    return true;
}

uint32_t lookup3(const uint8_t *k, uint64_t length) {
    uint32_t a, b, c;
    a = b = c = 0xdeadbeefu + static_cast<uint32_t>(length);
    auto word = [](const uint8_t *p) {
        return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) | (static_cast<uint32_t>(p[2]) << 16) |
               (static_cast<uint32_t>(p[3]) << 24);
    };
    while (length > 12) {
        a += word(k);
        b += word(k + 4);
        c += word(k + 8);
        a -= c; a ^= rotl(c, 4); c += b;
        b -= a; b ^= rotl(a, 6); a += c;
        c -= b; c ^= rotl(b, 8); b += a;
        a -= c; a ^= rotl(c, 16); c += b;
        b -= a; b ^= rotl(a, 19); a += c;
        c -= b; c ^= rotl(b, 4); b += a;
        length -= 12;
        k += 12;
    }
    if (length == 0) return c;
    for (uint64_t i = 0; i < length; ++i) {
        const uint32_t byte = k[i];
        if (i < 4) a += byte << (8u * static_cast<uint32_t>(i));
        else if (i < 8) b += byte << (8u * static_cast<uint32_t>(i - 4));
        else c += byte << (8u * static_cast<uint32_t>(i - 8));
    }
    c ^= b; c -= rotl(b, 14);
    a ^= c; a -= rotl(c, 11);
    b ^= a; b -= rotl(a, 25);
    c ^= b; c -= rotl(b, 16);
    a ^= c; a -= rotl(c, 4);
    b ^= a; b -= rotl(a, 14);
    c ^= b; c -= rotl(b, 24);
    return c;
}

Status File::open(const uint8_t *data, uint64_t size) {
    data_ = data;
    size_ = size;
    links_ = NothrowArray<Link>();
    names_ = NothrowArray<char>();
    linkCount_ = nameBytes_ = 0;
    if (data == nullptr) return Status::Malformed;
    static const uint8_t signature[8] = {0x89, 'H', 'D', 'F', '\r', '\n', 0x1A, '\n'};
    uint64_t at = 0;
    bool found = false;
    for (;;) {
        if (!in(at, 48)) break;
        if (memcmp(data + at, signature, 8) == 0) {
            found = true;
            break;
        }
        at = at == 0u ? 512u : at * 2u;
    }
    if (!found) return Status::Malformed;
    const uint8_t version = data[at + 8];
    uint64_t cursor;
    if (version == 0u) {
        if (!in(at, 24)) return Status::Malformed;
        offsetSize_ = data[at + 13];
        lengthSize_ = data[at + 14];
        cursor = at + 24;
    } else if (version == 2u || version == 3u) {
        offsetSize_ = data[at + 9];
        lengthSize_ = data[at + 10];
        cursor = at + 12;
    } else {
        return Status::Unsupported;  // version 1 (the indexed-storage variant) is not produced by SOFA tools
    }
    if ((offsetSize_ != 2u && offsetSize_ != 4u && offsetSize_ != 8u) || (lengthSize_ != 2u && lengthSize_ != 4u && lengthSize_ != 8u)) {
        return Status::Malformed;
    }
    if (!readOffsetField(cursor, &base_)) return Status::Malformed;
    if (base_ > size_) return Status::Malformed;
    if (version == 0u) {
        // base, free-space info, end of file, driver info, then the root group symbol table entry (name offset, header address)
        if (!readOffsetField(cursor + 4u * offsetSize_ + offsetSize_, &rootAddress_)) return Status::Malformed;
    } else {
        // base, extension, end of file, root group object header
        if (!readOffsetField(cursor + 3u * offsetSize_, &rootAddress_)) return Status::Malformed;
    }
    return loadRootLinks();
}

// A version 2 header block stores the lookup3 checksum of its bytes [start, end) in the four bytes at `end`.
bool File::checksumOk(uint64_t start, uint64_t end) const {
    uint64_t stored = 0;
    if (end < start || !in(start, end - start + 4u) || !read(end, 4, &stored)) return false;
    return lookup3(data_ + start, end - start) == static_cast<uint32_t>(stored);
}

Status File::loadHeader(uint64_t address, Header *header) const {
    header->count = 0;
    uint64_t p;
    if (!absolute(address, &p) || !in(p, 16)) return Status::Malformed;
    struct Chunk {
        uint64_t start, end;
    };
    Chunk chunks[kMaxHeaderChunks];
    uint32_t chunkCount = 0;
    uint64_t remaining = UINT64_MAX;
    bool v2 = memcmp(data_ + p, "OHDR", 4) == 0;
    bool creationOrder = false;
    uint64_t v = 0;
    if (v2) {
        if (data_[p + 4] != 2u) return Status::Unsupported;
        const uint8_t flags = data_[p + 5];
        uint64_t q = p + 6;
        if ((flags & 0x20u) != 0u) q += 16;
        if ((flags & 0x10u) != 0u) q += 4;
        const uint32_t width = 1u << (flags & 3u);
        if (!read(q, width, &v)) return Status::Malformed;
        q += width;
        if (!in(q, v) || !in(q + v, 4)) return Status::Malformed;
        if (!checksumOk(p, q + v)) return Status::Malformed;
        creationOrder = (flags & 4u) != 0u;
        chunks[chunkCount++] = {q, q + v};
    } else {
        if (data_[p] != 1u) return Status::Malformed;
        uint64_t count = 0, bytes = 0;
        if (!read(p + 2, 2, &count) || !read(p + 8, 4, &bytes) || !in(p + 16, bytes)) return Status::Malformed;
        remaining = count;
        chunks[chunkCount++] = {p + 16, p + 16 + bytes};
    }
    const uint32_t messageHeader = v2 ? (creationOrder ? 6u : 4u) : 8u;
    for (uint32_t next = 0; next < chunkCount; ++next) {
        uint64_t pos = chunks[next].start;
        const uint64_t end = chunks[next].end;
        while (remaining != 0u && end >= messageHeader && pos <= end - messageHeader) {
            uint64_t type = 0, bodySize = 0, flags = 0;
            if (v2) {
                if (!read(pos, 1, &type) || !read(pos + 1, 2, &bodySize) || !read(pos + 3, 1, &flags)) return Status::Malformed;
            } else {
                if (!read(pos, 2, &type) || !read(pos + 2, 2, &bodySize) || !read(pos + 4, 1, &flags)) return Status::Malformed;
            }
            const uint64_t body = pos + messageHeader;
            if (bodySize > end - body) return Status::Malformed;
            if (remaining != UINT64_MAX) --remaining;
            if (type == kMsgContinuation) {
                uint64_t where = 0, length = 0;
                if (bodySize < offsetSize_ + lengthSize_ || !readOffsetField(body, &where) || !read(body + offsetSize_, lengthSize_, &length)) {
                    return Status::Malformed;
                }
                uint64_t abs;
                if (!absolute(where, &abs) || !in(abs, length) || chunkCount >= kMaxHeaderChunks) return Status::Malformed;
                if (v2) {
                    if (length < 8 || memcmp(data_ + abs, "OCHK", 4) != 0 || !checksumOk(abs, abs + length - 4)) return Status::Malformed;
                    chunks[chunkCount++] = {abs + 4, abs + length - 4};
                } else {
                    chunks[chunkCount++] = {abs, abs + length};
                }
            } else if (type != 0u) {
                if (header->count >= kMaxMessages) return Status::Limit;
                header->messages[header->count++] = {static_cast<uint16_t>(type), static_cast<uint8_t>(flags), static_cast<uint32_t>(bodySize), body};
            }
            pos = body + bodySize;
        }
    }
    return Status::Ok;
}

Status File::checkNoDenseStorage(const Header &header) const {
    for (uint32_t i = 0; i < header.count; ++i) {
        const Message &m = header.messages[i];
        if (m.type != kMsgLinkInfo && m.type != kMsgAttributeInfo) continue;
        uint64_t flags = 0, heap = 0;
        if (m.size < 2u || !read(m.offset + 1, 1, &flags)) return Status::Malformed;
        uint64_t q = m.offset + 2u;
        if ((flags & 1u) != 0u) q += (m.type == kMsgLinkInfo) ? 8u : 2u;
        if (q + offsetSize_ > m.offset + m.size || !readOffsetField(q, &heap)) return Status::Malformed;
        if (!undefined(heap)) return Status::Unsupported;  // dense storage in a fractal heap
    }
    return Status::Ok;
}

Status File::parseDatatype(uint64_t offset, uint64_t length, Datatype *type) const {
    uint64_t classAndVersion = 0, bits = 0, size = 0;
    if (length < 8u || !read(offset, 1, &classAndVersion) || !read(offset + 1, 3, &bits) || !read(offset + 4, 4, &size)) return Status::Malformed;
    *type = Datatype();
    type->cls = static_cast<uint8_t>(classAndVersion & 0x0Fu);
    type->size = static_cast<uint32_t>(size);
    switch (type->cls) {
        case 0: {
            uint64_t bitOffset = 0, precision = 0;
            if (length < 12u || !read(offset + 8, 2, &bitOffset) || !read(offset + 10, 2, &precision)) return Status::Malformed;
            type->bigEndian = (bits & 1u) != 0u;
            type->isSigned = (bits & 8u) != 0u;
            const bool sizeOk = size == 1u || size == 2u || size == 4u || size == 8u;
            if (!sizeOk || bitOffset != 0u || precision != size * 8u) type->cls = 254;  // padded or odd-width integers: unsupported
            break;
        }
        case 1: {
            uint64_t bitOffset = 0, precision = 0, expLoc = 0, expSize = 0, mantLoc = 0, mantSize = 0, bias = 0;
            if (length < 20u || !read(offset + 8, 2, &bitOffset) || !read(offset + 10, 2, &precision) || !read(offset + 12, 1, &expLoc) ||
                !read(offset + 13, 1, &expSize) || !read(offset + 14, 1, &mantLoc) || !read(offset + 15, 1, &mantSize) || !read(offset + 16, 4, &bias)) {
                return Status::Malformed;
            }
            const uint64_t order = bits & 0x41u;  // bit 0 low order, bit 6 high order
            type->bigEndian = order == 1u;
            const uint64_t signLoc = (bits >> 8) & 0xFFu;
            bool ieee = (order == 0u || order == 1u) && bitOffset == 0u && precision == size * 8u && mantLoc == 0u && (bits & 0x30u) == 0x20u &&
                        signLoc == size * 8u - 1u;  // mantissa normalisation: implied leading one
            if (size == 4u) ieee = ieee && expLoc == 23u && expSize == 8u && mantSize == 23u && bias == 127u;
            else if (size == 8u) ieee = ieee && expLoc == 52u && expSize == 11u && mantSize == 52u && bias == 1023u;
            else ieee = false;
            if (!ieee) type->cls = 254;
            break;
        }
        case 3:
            type->paddingType = static_cast<uint8_t>((bits >> 0) & 0x0Fu);
            break;
        case 9: {
            type->vlenString = (bits & 0x0Fu) == 1u;
            if (!type->vlenString) {
                uint64_t baseClass = 0, baseSize = 0;
                if (length < 16u || !read(offset + 8, 1, &baseClass) || !read(offset + 12, 4, &baseSize)) return Status::Malformed;
                type->baseClass = static_cast<uint8_t>(baseClass & 0x0Fu);
                type->baseSize = static_cast<uint32_t>(baseSize);
            }
            break;
        }
        default: break;
    }
    return Status::Ok;
}

Status File::parseDataspace(uint64_t offset, uint64_t length, Dataspace *space) const {
    *space = Dataspace();
    uint64_t version = 0, rank = 0, flags = 0, kind = 1;
    if (length < 4u || !read(offset, 1, &version) || !read(offset + 1, 1, &rank) || !read(offset + 2, 1, &flags)) return Status::Malformed;
    uint64_t pos;
    if (version == 1u) {
        pos = offset + 8u;
    } else if (version == 2u) {
        if (!read(offset + 3, 1, &kind)) return Status::Malformed;
        pos = offset + 4u;
    } else {
        return Status::Unsupported;
    }
    if (rank > kMaxRank) return Status::Limit;
    if (version == 2u && kind == 2u) {
        space->count = 0;
        return Status::Ok;
    }
    if (pos + rank * lengthSize_ > offset + length) return Status::Malformed;
    uint64_t count = 1;
    for (uint32_t i = 0; i < rank; ++i) {
        uint64_t d = 0;
        if (!read(pos + static_cast<uint64_t>(i) * lengthSize_, lengthSize_, &d)) return Status::Malformed;
        if (d != 0u && count > (1ull << 40) / d) return Status::Limit;
        space->dims[i] = d;
        count *= d;
    }
    space->rank = static_cast<uint32_t>(rank);
    space->count = count;
    return Status::Ok;
}

Status File::parseAttribute(const Message &message, Attribute *attribute) const {
    if ((message.flags & 0x02u) != 0u) return Status::Unsupported;
    const uint64_t off = message.offset, end = message.offset + message.size;
    uint64_t version = 0, flags = 0, nameSize = 0, typeSize = 0, spaceSize = 0;
    if (message.size < 8u || !read(off, 1, &version) || !read(off + 2, 2, &nameSize) || !read(off + 4, 2, &typeSize) || !read(off + 6, 2, &spaceSize)) {
        return Status::Malformed;
    }
    uint64_t pos = off + 8u;
    bool padded = false;
    if (version == 1u) {
        padded = true;
    } else if (version == 2u || version == 3u) {
        if (!read(off + 1, 1, &flags)) return Status::Malformed;
        if ((flags & 3u) != 0u) return Status::Unsupported;  // shared datatype or dataspace
        if (version == 3u) pos += 1u;
    } else {
        return Status::Unsupported;
    }
    const uint64_t nameField = padded ? padTo8(nameSize) : nameSize, typeField = padded ? padTo8(typeSize) : typeSize,
                   spaceField = padded ? padTo8(spaceSize) : spaceSize;
    if (pos > end || nameField > end - pos || typeField > end - pos - nameField || spaceField > end - pos - nameField - typeField) return Status::Malformed;
    if (nameSize == 0u) return Status::Malformed;
    attribute->nameOffset = pos;
    attribute->nameSize = static_cast<uint32_t>(nameSize);
    Status s = parseDatatype(pos + nameField, typeSize, &attribute->type);
    if (s != Status::Ok) return s;
    s = parseDataspace(pos + nameField + typeField, spaceSize, &attribute->space);
    if (s != Status::Ok) return s;
    attribute->dataOffset = pos + nameField + typeField + spaceField;
    attribute->dataLength = end - attribute->dataOffset;
    return Status::Ok;
}

Status File::globalHeapObject(uint64_t heapAddress, uint32_t index, uint64_t *offset, uint64_t *length) const {
    uint64_t abs, collection = 0;
    if (!absolute(heapAddress, &abs) || !in(abs, 8u + lengthSize_) || memcmp(data_ + abs, "GCOL", 4) != 0 || data_[abs + 4] != 1u) return Status::Malformed;
    if (!read(abs + 8, lengthSize_, &collection) || !in(abs, collection)) return Status::Malformed;
    const uint64_t end = abs + collection;
    uint64_t pos = abs + 8u + lengthSize_;
    const uint64_t objectHeader = 8u + lengthSize_;
    while (pos <= end && end - pos >= objectHeader) {
        uint64_t id = 0, size = 0;
        if (!read(pos, 2, &id) || !read(pos + 8, lengthSize_, &size)) return Status::Malformed;
        if (id == 0u) break;
        const uint64_t dataAt = pos + objectHeader;
        if (size > end - dataAt) return Status::Malformed;
        if (id == index) {
            *offset = dataAt;
            *length = size;
            return Status::Ok;
        }
        const uint64_t step = padTo8(size);
        if (step > end - dataAt) break;
        pos = dataAt + step;
    }
    return Status::NotFound;
}

Status File::addLink(const char *name, uint64_t length, uint64_t address) {
    if (linkCount_ >= kMaxLinks || length == 0u || length > kMaxNameBytes || nameBytes_ + length + 1u > names_.size()) return Status::Limit;
    memcpy(names_.data() + nameBytes_, name, length);
    names_[nameBytes_ + length] = '\0';
    links_[linkCount_++] = {nameBytes_, static_cast<uint32_t>(length), address};
    nameBytes_ += static_cast<uint32_t>(length) + 1u;
    return Status::Ok;
}

Status File::walkGroupTree(uint64_t nodeAddress, uint64_t heapData, uint64_t heapSize, uint32_t depth, uint32_t *budget) {
    if (depth > kMaxTreeDepth || *budget == 0u) return Status::Limit;
    --*budget;
    uint64_t abs, entries = 0;
    if (!absolute(nodeAddress, &abs) || !in(abs, 8u + 2u * offsetSize_) || memcmp(data_ + abs, "TREE", 4) != 0 || data_[abs + 4] != 0u) return Status::Malformed;
    const uint8_t level = data_[abs + 5];
    if (!read(abs + 6, 2, &entries)) return Status::Malformed;
    const uint64_t first = abs + 8u + 2u * offsetSize_, stride = lengthSize_ + offsetSize_;
    if (!in(first, entries * stride + lengthSize_)) return Status::Malformed;
    for (uint64_t i = 0; i < entries; ++i) {
        uint64_t child = 0;
        if (!readOffsetField(first + i * stride + lengthSize_, &child)) return Status::Malformed;
        if (level > 0u) {
            uint64_t childAbs;
            if (!absolute(child, &childAbs) || !in(childAbs, 6) || data_[childAbs + 5] + 1u != level) return Status::Malformed;
            const Status s = walkGroupTree(child, heapData, heapSize, depth + 1u, budget);
            if (s != Status::Ok) return s;
            continue;
        }
        uint64_t node, symbols = 0;
        if (!absolute(child, &node) || !in(node, 8) || memcmp(data_ + node, "SNOD", 4) != 0 || data_[node + 4] != 1u || !read(node + 6, 2, &symbols)) {
            return Status::Malformed;
        }
        const uint64_t entrySize = 2u * offsetSize_ + 24u;
        if (!in(node + 8, symbols * entrySize)) return Status::Malformed;
        for (uint64_t k = 0; k < symbols; ++k) {
            const uint64_t entry = node + 8u + k * entrySize;
            uint64_t nameOffset = 0, header = 0;
            if (!readOffsetField(entry, &nameOffset) || !readOffsetField(entry + offsetSize_, &header)) return Status::Malformed;
            if (nameOffset >= heapSize) return Status::Malformed;
            const uint64_t nameAt = heapData + nameOffset;
            uint64_t length = 0;
            while (nameOffset + length < heapSize && data_[nameAt + length] != 0u) ++length;
            if (nameOffset + length >= heapSize) return Status::Malformed;  // unterminated
            const Status s = addLink(reinterpret_cast<const char *>(data_ + nameAt), length, header);
            if (s != Status::Ok) return s;
        }
    }
    return Status::Ok;
}

Status File::loadRootLinks() {
    if (!links_.allocate(kMaxLinks) || !names_.allocate(kMaxNameBytes)) return Status::Limit;
    Header *header = new (std::nothrow) Header();
    if (header == nullptr) return Status::Limit;
    struct Guard {
        Header *h;
        ~Guard() { delete h; }
    } guard{header};
    Status s = loadHeader(rootAddress_, header);
    if (s != Status::Ok) return s;
    s = checkNoDenseStorage(*header);
    if (s != Status::Ok) return s;
    for (uint32_t i = 0; i < header->count; ++i) {
        const Message &m = header->messages[i];
        if (m.type == kMsgSymbolTable) {
            uint64_t tree = 0, heap = 0, heapAbs, segmentSize = 0, segmentAddress = 0, segmentAbs;
            if (m.size < 2u * offsetSize_ || !readOffsetField(m.offset, &tree) || !readOffsetField(m.offset + offsetSize_, &heap)) return Status::Malformed;
            if (!absolute(heap, &heapAbs) || !in(heapAbs, 8u + 2u * lengthSize_ + offsetSize_) || memcmp(data_ + heapAbs, "HEAP", 4) != 0 ||
                data_[heapAbs + 4] != 0u || !read(heapAbs + 8, lengthSize_, &segmentSize) ||
                !readOffsetField(heapAbs + 8u + 2u * lengthSize_, &segmentAddress) || !absolute(segmentAddress, &segmentAbs) || !in(segmentAbs, segmentSize)) {
                return Status::Malformed;
            }
            uint32_t budget = kMaxTreeNodes;
            s = walkGroupTree(tree, segmentAbs, segmentSize, 0, &budget);
            if (s != Status::Ok) return s;
        } else if (m.type == kMsgLink) {
            if ((m.flags & 0x02u) != 0u) return Status::Unsupported;
            uint64_t flags = 0, nameLength = 0, type = 0, pos = m.offset + 2u;
            const uint64_t end = m.offset + m.size;
            if (m.size < 3u || data_[m.offset] != 1u || !read(m.offset + 1, 1, &flags)) return Status::Malformed;
            if ((flags & 0x08u) != 0u && !read(pos++, 1, &type)) return Status::Malformed;
            if ((flags & 0x04u) != 0u) pos += 8u;
            if ((flags & 0x10u) != 0u) pos += 1u;
            const uint32_t width = 1u << (flags & 3u);
            if (!read(pos, width, &nameLength)) return Status::Malformed;
            pos += width;
            if (pos > end || nameLength > end - pos) return Status::Malformed;
            const uint64_t nameAt = pos;
            pos += nameLength;
            if (type != 0u) continue;  // soft and external links are not followed
            uint64_t address = 0;
            if (pos + offsetSize_ > end || !readOffsetField(pos, &address)) return Status::Malformed;
            s = addLink(reinterpret_cast<const char *>(data_ + nameAt), nameLength, address);
            if (s != Status::Ok) return s;
        }
    }
    return Status::Ok;
}

Status File::findChild(const char *name, uint64_t *objectAddress) const {
    for (uint32_t i = 0; i < linkCount_; ++i) {
        if (strcmp(names_.data() + links_[i].nameOffset, name) == 0) {
            *objectAddress = links_[i].address;
            return Status::Ok;
        }
    }
    return Status::NotFound;
}

Status File::loadDataset(uint64_t objectAddress, Dataset *dataset) const {
    *dataset = Dataset();
    Header *header = new (std::nothrow) Header();
    if (header == nullptr) return Status::Limit;
    struct Guard {
        Header *h;
        ~Guard() { delete h; }
    } guard{header};
    Status s = loadHeader(objectAddress, header);
    if (s != Status::Ok) return s;
    bool haveSpace = false, haveType = false, haveLayout = false;
    for (uint32_t i = 0; i < header->count; ++i) {
        const Message &m = header->messages[i];
        const bool consumed = m.type == kMsgDataspace || m.type == kMsgDatatype || m.type == kMsgLayout || m.type == kMsgFilterPipeline;
        if (consumed && (m.flags & 0x02u) != 0u) return Status::Unsupported;  // shared message
        if (m.type == kMsgDataspace) {
            s = parseDataspace(m.offset, m.size, &dataset->space);
            haveSpace = true;
        } else if (m.type == kMsgDatatype) {
            s = parseDatatype(m.offset, m.size, &dataset->type);
            haveType = true;
        } else if (m.type == kMsgLayout) {
            uint64_t version = 0, cls = 0;
            if (m.size < 2u || !read(m.offset, 1, &version) || !read(m.offset + 1, 1, &cls)) return Status::Malformed;
            if (version != 3u) return Status::Unsupported;  // versions 1 and 2 are legacy, 4 adds new chunk indexes
            dataset->layoutClass = static_cast<uint8_t>(cls);
            if (cls == 0u) {
                uint64_t bytes = 0;
                if (m.size < 4u || !read(m.offset + 2, 2, &bytes) || bytes > m.size - 4u) return Status::Malformed;
                dataset->dataSize = bytes;
                dataset->compactOffset = m.offset + 4u;
            } else if (cls == 1u) {
                if (m.size < 2u + offsetSize_ + lengthSize_ || !readOffsetField(m.offset + 2, &dataset->address) ||
                    !read(m.offset + 2u + offsetSize_, lengthSize_, &dataset->dataSize)) {
                    return Status::Malformed;
                }
            } else if (cls == 2u) {
                uint64_t dims = 0;
                if (m.size < 3u + offsetSize_ || !read(m.offset + 2, 1, &dims) || dims < 2u || dims > kMaxRank + 1u) return Status::Malformed;
                if (!readOffsetField(m.offset + 3, &dataset->address) || m.size < 3u + offsetSize_ + 4u * dims) return Status::Malformed;
                for (uint32_t k = 0; k + 1u < dims; ++k) {
                    uint64_t d = 0;
                    if (!read(m.offset + 3u + offsetSize_ + 4u * k, 4, &d) || d == 0u) return Status::Malformed;
                    dataset->chunkDims[k] = static_cast<uint32_t>(d);
                }
                uint64_t elementSize = 0;
                if (!read(m.offset + 3u + offsetSize_ + 4u * (dims - 1u), 4, &elementSize)) return Status::Malformed;
                dataset->chunkRank = static_cast<uint32_t>(dims - 1u);
                dataset->chunkElementSize = static_cast<uint32_t>(elementSize);
            } else {
                return Status::Unsupported;
            }
            haveLayout = true;
        } else if (m.type == kMsgFill) {
            // Version 1/2: version, allocation time, write time, defined flag, then (v1 always, v2 when defined) size and value.
            // Version 3: version, flags (bit 5 = defined), then size and value.
            uint64_t version = 0, a = 0, size = 0, valueAt = 0;
            bool defined = false;
            if (m.size < 2u || !read(m.offset, 1, &version)) return Status::Malformed;
            if (version == 3u) {
                if (!read(m.offset + 1, 1, &a)) return Status::Malformed;
                defined = (a & 0x20u) != 0u;
                valueAt = 2u;
            } else if (version == 1u || version == 2u) {
                if (m.size < 4u || !read(m.offset + 3, 1, &a)) return Status::Malformed;
                defined = a != 0u;
                valueAt = 4u;
            } else {
                return Status::Unsupported;
            }
            if (defined) {
                if (m.size < valueAt + 4u || !read(m.offset + valueAt, 4, &size) || size > m.size - valueAt - 4u) return Status::Malformed;
                if (size != 0u) {
                    if (size > sizeof(dataset->fillBytes)) return Status::Unsupported;
                    for (uint64_t j = 0; j < size; ++j) dataset->fillBytes[j] = data_[m.offset + valueAt + 4u + j];
                    dataset->fillDefined = true;
                    dataset->fillSize = static_cast<uint8_t>(size);
                }
            }
        } else if (m.type == kMsgFilterPipeline) {
            uint64_t version = 0, count = 0;
            if (m.size < 2u || !read(m.offset, 1, &version) || !read(m.offset + 1, 1, &count)) return Status::Malformed;
            if (count > 8u) return Status::Unsupported;
            uint64_t pos = m.offset + (version == 1u ? 8u : 2u);
            const uint64_t end = m.offset + m.size;
            if (version != 1u && version != 2u) return Status::Unsupported;
            for (uint32_t f = 0; f < count; ++f) {
                uint64_t id = 0, nameLength = 0, valueCount = 0, p0 = 0;
                if (!read(pos, 2, &id)) return Status::Malformed;
                pos += 2;
                if (version == 1u || id >= 256u) {
                    if (!read(pos, 2, &nameLength)) return Status::Malformed;
                    pos += 2;
                }
                if (!read(pos + 2, 2, &valueCount)) return Status::Malformed;  // after the flags field
                pos += 4;
                const uint64_t nameField = version == 1u ? padTo8(nameLength) : nameLength;
                if (nameField > end - pos) return Status::Malformed;
                pos += nameField;
                if (valueCount * 4u > end - pos) return Status::Malformed;
                if (valueCount > 0u) read(pos, 4, &p0);
                pos += valueCount * 4u;
                if (version == 1u && (valueCount & 1u) != 0u) pos += 4u;
                if (pos > end) return Status::Malformed;
                if (id != 1u && id != 2u) return Status::Unsupported;  // only deflate and shuffle
                dataset->filters[dataset->filterCount++] = {static_cast<uint16_t>(id), static_cast<uint32_t>(p0)};
            }
        }
        if (s != Status::Ok) return s;
    }
    if (!haveSpace || !haveType || !haveLayout) return Status::Malformed;
    return Status::Ok;
}

Status File::walkChunkTree(const Dataset &dataset, uint64_t nodeAddress, uint32_t depth, ChunkContext *context) const {
    if (depth > kMaxTreeDepth || context->nodeBudget == 0u) return Status::Limit;
    --context->nodeBudget;
    uint64_t abs, entries = 0;
    if (!absolute(nodeAddress, &abs) || !in(abs, 8u + 2u * offsetSize_) || memcmp(data_ + abs, "TREE", 4) != 0 || data_[abs + 4] != 1u) return Status::Malformed;
    const uint8_t level = data_[abs + 5];
    if (!read(abs + 6, 2, &entries)) return Status::Malformed;
    const uint64_t keySize = 8u + 8u * (dataset.space.rank + 1u), stride = keySize + offsetSize_;
    const uint64_t first = abs + 8u + 2u * offsetSize_;
    if (!in(first, entries * stride + keySize)) return Status::Malformed;
    for (uint64_t i = 0; i < entries; ++i) {
        const uint64_t key = first + i * stride;
        uint64_t child = 0;
        if (!readOffsetField(key + keySize, &child)) return Status::Malformed;
        if (level > 0u) {
            uint64_t childAbs;
            if (!absolute(child, &childAbs) || !in(childAbs, 6) || data_[childAbs + 5] + 1u != level) return Status::Malformed;
            const Status s = walkChunkTree(dataset, child, depth + 1u, context);
            if (s != Status::Ok) return s;
        } else {
            const Status s = processChunk(dataset, key, child, context);
            if (s != Status::Ok) return s;
        }
    }
    return Status::Ok;
}

Status File::processChunk(const Dataset &dataset, uint64_t keyOffset, uint64_t childAddress, ChunkContext *context) const {
    const Dataspace &space = dataset.space;
    const uint32_t rank = space.rank;
    if (++context->seen > context->expectedChunks) return Status::Malformed;  // more chunks than the dataspace can hold
    uint64_t storedSize = 0, mask = 0, offsets[kMaxRank + 1] = {};
    if (!read(keyOffset, 4, &storedSize) || !read(keyOffset + 4, 4, &mask)) return Status::Malformed;
    for (uint32_t i = 0; i <= rank; ++i) {
        if (!read(keyOffset + 8u + 8u * i, 8, &offsets[i])) return Status::Malformed;
    }
    for (uint32_t i = 0; i < rank; ++i) {
        if (offsets[i] >= space.dims[i] || offsets[i] % dataset.chunkDims[i] != 0u) return Status::Malformed;
    }
    if (offsets[rank] != 0u) return Status::Malformed;
    uint64_t abs;
    if (!absolute(childAddress, &abs) || !in(abs, storedSize)) return Status::Malformed;

    const uint8_t *current = data_ + abs;
    uint64_t currentSize = storedSize;
    uint8_t *scratch[2] = {context->bufferA.data(), context->bufferB.data()};
    for (uint32_t f = dataset.filterCount; f-- > 0u;) {
        if ((mask >> f) & 1u) continue;  // the writer skipped this filter for this chunk
        const Filter &filter = dataset.filters[f];
        uint8_t *target = current == scratch[0] ? scratch[1] : scratch[0];
        if (filter.id == 1u) {
            size_t produced = 0;
            if (sofa::zlibInflate(current, currentSize, target, context->chunkBytes, &produced) != sofa::InflateStatus::Ok) return Status::Malformed;
            currentSize = produced;
        } else {
            if (filter.param0 == 0u || currentSize != context->chunkBytes) return Status::Malformed;
            unshuffle(current, target, currentSize, filter.param0);
        }
        current = target;
    }
    if (currentSize != context->chunkBytes) return Status::Malformed;

    // Scatter the (possibly clipped) chunk into the row-major output.
    uint64_t extent[kMaxRank], destStride[kMaxRank], srcStride[kMaxRank];
    for (uint32_t i = 0; i < rank; ++i) extent[i] = dataset.chunkDims[i] < space.dims[i] - offsets[i] ? dataset.chunkDims[i] : space.dims[i] - offsets[i];
    destStride[rank - 1] = 1;
    srcStride[rank - 1] = 1;
    for (uint32_t i = rank - 1; i-- > 0u;) {
        destStride[i] = destStride[i + 1] * space.dims[i + 1];
        srcStride[i] = srcStride[i + 1] * dataset.chunkDims[i + 1];
    }
    uint64_t index[kMaxRank] = {};
    for (;;) {
        uint64_t dest = offsets[rank - 1], src = 0;
        for (uint32_t k = 0; k + 1u < rank; ++k) {
            dest += (offsets[k] + index[k]) * destStride[k];
            src += index[k] * srcStride[k];
        }
        convertRow(current + src * dataset.type.size, dataset.type, extent[rank - 1], context->out + dest);
        int k = static_cast<int>(rank) - 2;
        while (k >= 0 && ++index[k] >= extent[k]) index[k--] = 0;
        if (k < 0) break;
    }
    return Status::Ok;
}

Status File::readFloats(const Dataset &dataset, float *out, uint64_t capacity) const {
    const Datatype &type = dataset.type;
    if (type.cls != 0u && type.cls != 1u) return Status::UnsupportedType;
    const uint64_t count = dataset.space.count;
    if (count > capacity || out == nullptr) return Status::Limit;
    float fill = 0.0f;  // unallocated storage and unwritten chunks read as the fill value (G74)
    if (dataset.fillDefined && dataset.fillSize == type.size) convertRow(dataset.fillBytes, type, 1, &fill);
    for (uint64_t i = 0; i < count; ++i) out[i] = fill;
    if (count == 0u) return Status::Ok;
    const uint64_t bytes = count * type.size;  // count <= 2^40 and size <= 8
    if (dataset.layoutClass == 0u) {
        if (dataset.dataSize < bytes || !in(dataset.compactOffset, bytes)) return Status::Malformed;
        convertRow(data_ + dataset.compactOffset, type, count, out);
        return Status::Ok;
    }
    if (dataset.layoutClass == 1u) {
        if (undefined(dataset.address)) return Status::Ok;  // never written: the fill value
        uint64_t abs;
        if (dataset.dataSize < bytes || !absolute(dataset.address, &abs) || !in(abs, bytes)) return Status::Malformed;
        convertRow(data_ + abs, type, count, out);
        return Status::Ok;
    }
    // Chunked.
    const Dataspace &space = dataset.space;
    if (space.rank == 0u || dataset.chunkRank != space.rank || dataset.chunkElementSize != type.size) return Status::Malformed;
    if (undefined(dataset.address)) return Status::Ok;  // no chunk was ever written
    ChunkContext context;
    context.out = out;
    uint64_t chunkElements = 1, chunks = 1;
    for (uint32_t i = 0; i < space.rank; ++i) {
        if (dataset.chunkDims[i] == 0u || chunkElements > kMaxChunkBytes / dataset.chunkDims[i]) return Status::Limit;
        chunkElements *= dataset.chunkDims[i];
        chunks *= (space.dims[i] + dataset.chunkDims[i] - 1u) / dataset.chunkDims[i];
    }
    context.chunkBytes = chunkElements * type.size;
    if (context.chunkBytes > kMaxChunkBytes) return Status::Limit;
    context.expectedChunks = chunks;
    if (!context.bufferA.allocate(context.chunkBytes) || !context.bufferB.allocate(context.chunkBytes)) return Status::Limit;
    return walkChunkTree(dataset, dataset.address, 0, &context);
}

Status File::stringValue(const Attribute &attribute, char *out, size_t capacity) const {
    if (capacity == 0u) return Status::Limit;
    out[0] = '\0';
    const Datatype &type = attribute.type;
    const uint8_t *source = nullptr;
    uint64_t length = 0;
    if (attribute.space.count == 0u) return Status::NotFound;
    if (type.cls == 3u) {
        if (type.size == 0u || attribute.dataLength < type.size) return Status::Malformed;
        source = data_ + attribute.dataOffset;
        length = type.size;
        uint64_t n = 0;
        while (n < length && source[n] != 0u) ++n;
        length = n;
        if (type.paddingType == 2u) {
            while (length > 0u && source[length - 1u] == ' ') --length;
        }
    } else if (type.cls == 9u && type.vlenString) {
        uint64_t len = 0, heap = 0, index = 0, at = 0, objectLength = 0;
        const uint64_t base = attribute.dataOffset;
        if (type.size < 8u + offsetSize_ || attribute.dataLength < type.size || !read(base, 4, &len) || !readOffsetField(base + 4, &heap) ||
            !read(base + 4u + offsetSize_, 4, &index)) {
            return Status::Malformed;
        }
        if (len == 0u) return Status::Ok;
        const Status s = globalHeapObject(heap, static_cast<uint32_t>(index), &at, &objectLength);
        if (s != Status::Ok) return s == Status::NotFound ? Status::Malformed : s;
        source = data_ + at;
        length = len < objectLength ? len : objectLength;
        uint64_t n = 0;
        while (n < length && source[n] != 0u) ++n;
        length = n;
    } else {
        return Status::NotFound;
    }
    if (length > capacity - 1u) length = capacity - 1u;
    if (length != 0u) memcpy(out, source, length);
    out[length] = '\0';
    return Status::Ok;
}

Status File::stringAttribute(uint64_t objectAddress, const char *name, char *out, size_t capacity) const {
    Header *header = new (std::nothrow) Header();
    if (header == nullptr) return Status::Limit;
    struct Guard {
        Header *h;
        ~Guard() { delete h; }
    } guard{header};
    Status s = loadHeader(objectAddress, header);
    if (s != Status::Ok) return s;
    s = checkNoDenseStorage(*header);
    if (s != Status::Ok) return s;
    const size_t nameLength = strlen(name);
    for (uint32_t i = 0; i < header->count; ++i) {
        if (header->messages[i].type != kMsgAttribute) continue;
        Attribute attribute;
        s = parseAttribute(header->messages[i], &attribute);
        if (s != Status::Ok) return s;
        if (attribute.nameSize != nameLength + 1u || memcmp(data_ + attribute.nameOffset, name, nameLength + 1u) != 0) continue;
        return stringValue(attribute, out, capacity);
    }
    return Status::NotFound;
}

Status File::collectStringAttributes(uint64_t objectAddress, StringAttributes *store) const {
    if (!store->arena.allocate(StringAttributes::kArenaBytes) || !store->entries.allocate(StringAttributes::kMaxEntries)) return Status::Limit;
    store->count = store->used = 0;
    Header *header = new (std::nothrow) Header();
    if (header == nullptr) return Status::Limit;
    struct Guard {
        Header *h;
        ~Guard() { delete h; }
    } guard{header};
    Status s = loadHeader(objectAddress, header);
    if (s != Status::Ok) return s;
    s = checkNoDenseStorage(*header);
    if (s != Status::Ok) return s;
    for (uint32_t i = 0; i < header->count; ++i) {
        if (header->messages[i].type != kMsgAttribute) continue;
        Attribute attribute;
        s = parseAttribute(header->messages[i], &attribute);
        if (s != Status::Ok) return s;
        const bool stringLike = attribute.type.cls == 3u || (attribute.type.cls == 9u && attribute.type.vlenString);
        if (!stringLike) continue;
        const uint32_t nameBytes = attribute.nameSize;
        if (store->count >= StringAttributes::kMaxEntries || store->used + nameBytes + 2u > StringAttributes::kArenaBytes) return Status::Limit;
        char *nameAt = store->arena.data() + store->used;
        memcpy(nameAt, data_ + attribute.nameOffset, nameBytes);
        nameAt[nameBytes - 1u] = '\0';  // the stored size includes the terminator; make it certain
        const uint32_t valueOffset = store->used + nameBytes;
        s = stringValue(attribute, store->arena.data() + valueOffset, StringAttributes::kArenaBytes - valueOffset);
        if (s == Status::NotFound) continue;
        if (s != Status::Ok) return s;
        store->entries[store->count++] = {store->used, valueOffset};
        store->used = valueOffset + static_cast<uint32_t>(strlen(store->arena.data() + valueOffset)) + 1u;
    }
    return Status::Ok;
}

Status File::dimensionNames(uint64_t objectAddress, char *out, size_t capacity) const {
    if (capacity == 0u) return Status::Limit;
    out[0] = '\0';
    Header *header = new (std::nothrow) Header();
    if (header == nullptr) return Status::Limit;
    struct Guard {
        Header *h;
        ~Guard() { delete h; }
    } guard{header};
    Status s = loadHeader(objectAddress, header);
    if (s != Status::Ok) return s;
    s = checkNoDenseStorage(*header);
    if (s != Status::Ok) return s;
    for (uint32_t i = 0; i < header->count; ++i) {
        if (header->messages[i].type != kMsgAttribute) continue;
        Attribute attribute;
        s = parseAttribute(header->messages[i], &attribute);
        if (s != Status::Ok) return s;
        if (attribute.nameSize != 15u || memcmp(data_ + attribute.nameOffset, "DIMENSION_LIST", 15) != 0) continue;
        const Datatype &type = attribute.type;
        if (type.cls != 9u || type.vlenString || attribute.space.rank != 1u || attribute.space.count > kMaxRank) return Status::Unsupported;
        if (type.size < 8u + offsetSize_ || attribute.dataLength < attribute.space.count * type.size) return Status::Malformed;
        size_t used = 0;
        for (uint64_t d = 0; d < attribute.space.count; ++d) {
            const uint64_t element = attribute.dataOffset + d * type.size;
            uint64_t length = 0, heap = 0, index = 0, at = 0, objectLength = 0, reference = 0;
            if (!read(element, 4, &length) || !readOffsetField(element + 4, &heap) || !read(element + 4u + offsetSize_, 4, &index)) return Status::Malformed;
            if (length == 0u) continue;
            s = globalHeapObject(heap, static_cast<uint32_t>(index), &at, &objectLength);
            if (s != Status::Ok) return s == Status::NotFound ? Status::Malformed : s;
            if (objectLength < offsetSize_ || !readOffsetField(at, &reference)) return Status::Malformed;
            for (uint32_t l = 0; l < linkCount_; ++l) {
                if (links_[l].address != reference) continue;
                if (used + links_[l].nameLength + 1u > capacity) return Status::Limit;
                memcpy(out + used, names_.data() + links_[l].nameOffset, links_[l].nameLength);
                used += links_[l].nameLength;
                out[used] = '\0';
                break;
            }
        }
        return Status::Ok;
    }
    return Status::Ok;
}

}  // namespace n60::hdf5
