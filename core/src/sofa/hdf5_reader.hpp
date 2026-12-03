#pragma once
// E21 S12 G66a: a read-only HDF5 reader for the subset of the format that AES69 (SOFA) files use. Written from the public
// HDF5 File Format Specification, version 3.0. Control thread only (file import), never called from an audio callback.
// Allocation: the root link table and per-read scratch (heap, nothrow). Untrusted input: every offset and length is checked
// against the buffer, nesting is depth limited, node and chunk counts are budgeted, and nothing throws.
//
// Supported: superblock versions 0, 2 and 3 (an offset and length size of 2, 4 or 8); object headers version 1 and 2 with
// continuation blocks; root group as a symbol table (version 1 B-tree, local heap, SNOD nodes) or as link messages; dataspace
// versions 1 and 2; datatypes: IEEE float32/float64, fixed-point integers of 1, 2, 4 and 8 bytes (either byte order), fixed
// strings, variable-length strings and variable-length sequences of references (read through global heaps); attribute messages
// versions 1 to 3; data layout version 3 (compact, contiguous, chunked with a version 1 B-tree); filters deflate and shuffle.
// Not supported (reported as Unsupported, never guessed): dense link or attribute storage (fractal heap), layout version 4
// chunk indexes, other filters, compound and enumerated data, external files, shared messages, userblock-relative tricks
// beyond the base address. Group traversal covers the root group only: SOFA variables and dimension scales live there.

#include <cstddef>
#include <cstdint>

#include "n60/nothrow_array.hpp"

namespace n60::hdf5 {

enum class Status {
    Ok = 0,
    Malformed,        // structure out of range, wrong signature, impossible value
    Unsupported,      // valid HDF5 that this reader does not implement
    UnsupportedType,  // a datatype that cannot be converted to float
    Limit,            // a budget (size, count, depth) was exceeded or an allocation failed
    NotFound,
};

constexpr uint32_t kMaxRank = 4;

struct Datatype {
    uint8_t cls = 255;  // 0 fixed-point, 1 float, 3 string, 7 reference, 9 variable length
    uint32_t size = 0;
    bool bigEndian = false;
    bool isSigned = false;
    bool vlenString = false;
    uint8_t paddingType = 0;  // strings: 0 null terminate, 1 null pad, 2 space pad
    uint8_t baseClass = 255;  // variable-length sequences
    uint32_t baseSize = 0;
};

struct Dataspace {
    uint32_t rank = 0;
    uint64_t dims[kMaxRank] = {};
    uint64_t count = 0;  // elements; 1 for a scalar, 0 for a null dataspace
};

struct Filter {
    uint16_t id = 0;
    uint32_t param0 = 0;  // first client-data value (the shuffle element size)
};

struct Dataset {
    Datatype type;
    Dataspace space;
    uint8_t layoutClass = 255;  // 0 compact, 1 contiguous, 2 chunked
    uint64_t address = 0;       // contiguous data or chunk B-tree (file-relative, undefined = all ones)
    uint64_t dataSize = 0;      // contiguous size or compact size
    uint64_t compactOffset = 0;  // absolute buffer offset of compact data
    uint32_t chunkDims[kMaxRank] = {};
    uint32_t chunkRank = 0;         // layout dimensionality minus the element-size dimension
    uint32_t chunkElementSize = 0;
    Filter filters[8];
    uint32_t filterCount = 0;
    // Fill value message (G74): the value unallocated storage and unwritten chunks read as, in the dataset's own type.
    bool fillDefined = false;
    uint8_t fillBytes[8] = {};
    uint8_t fillSize = 0;
};

// Root-group attribute strings, stored back to back as name NUL value NUL.
struct StringAttributes {
    static constexpr uint32_t kMaxEntries = 512;
    static constexpr uint32_t kArenaBytes = 1u << 18;
    struct Entry {
        uint32_t nameOffset, valueOffset;
    };
    NothrowArray<char> arena;
    NothrowArray<Entry> entries;
    uint32_t count = 0;
    uint32_t used = 0;
    // The value of the named attribute, or null.
    const char *find(const char *name) const;
};

// Jenkins lookup3 (hashlittle, initial value 0), the checksum of HDF5 version 2 object headers (public domain, B. Jenkins 2006).
uint32_t lookup3(const uint8_t *data, uint64_t length);

class File {
public:
    // Parses the superblock and the root group's links. The buffer must outlive the File.
    Status open(const uint8_t *data, uint64_t size);

    uint64_t rootAddress() const { return rootAddress_; }
    Status findChild(const char *name, uint64_t *objectAddress) const;
    Status loadDataset(uint64_t objectAddress, Dataset *dataset) const;
    // Converts every element to float (row-major, the file's index order). `out` holds `capacity` floats and must have
    // at least space.count entries. Unallocated storage reads as the fill value, zero when the file defines none.
    Status readFloats(const Dataset &dataset, float *out, uint64_t capacity) const;
    // The first element of a string attribute (fixed or variable length) as text; NotFound when absent or not a string.
    Status stringAttribute(uint64_t objectAddress, const char *name, char *out, size_t capacity) const;
    // Every string attribute of the object into `store`; other attribute types are skipped.
    Status collectStringAttributes(uint64_t objectAddress, StringAttributes *store) const;
    // The names of the dimension scales attached through the netCDF-4 / HDF5 DIMENSION_LIST attribute, concatenated
    // ("MRN"); empty when the attribute is absent.
    Status dimensionNames(uint64_t objectAddress, char *out, size_t capacity) const;

private:
    struct Link {
        uint32_t nameOffset;
        uint32_t nameLength;
        uint64_t address;
    };
    static constexpr uint32_t kMaxLinks = 2048;
    static constexpr uint32_t kMaxMessages = 512;
    struct Message {
        uint16_t type;
        uint8_t flags;
        uint32_t size;
        uint64_t offset;  // absolute buffer offset of the message body
    };
    struct Header {
        Message messages[kMaxMessages];
        uint32_t count = 0;
    };
    struct Attribute;
    struct ChunkContext;

    bool in(uint64_t offset, uint64_t length) const { return offset <= size_ && length <= size_ - offset; }
    bool read(uint64_t offset, uint32_t width, uint64_t *value) const;
    bool readOffsetField(uint64_t offset, uint64_t *value) const { return read(offset, offsetSize_, value); }
    bool absolute(uint64_t address, uint64_t *result) const;
    bool undefined(uint64_t address) const;
    bool checksumOk(uint64_t start, uint64_t end) const;

    Status loadHeader(uint64_t address, Header *header) const;
    Status parseDatatype(uint64_t offset, uint64_t length, Datatype *type) const;
    Status parseDataspace(uint64_t offset, uint64_t length, Dataspace *space) const;
    Status parseAttribute(const Message &message, Attribute *attribute) const;
    Status checkNoDenseStorage(const Header &header) const;
    Status globalHeapObject(uint64_t heapAddress, uint32_t index, uint64_t *offset, uint64_t *length) const;
    Status stringValue(const Attribute &attribute, char *out, size_t capacity) const;
    Status loadRootLinks();
    Status walkGroupTree(uint64_t nodeAddress, uint64_t heapData, uint64_t heapSize, uint32_t depth, uint32_t *budget);
    Status addLink(const char *name, uint64_t length, uint64_t address);
    Status walkChunkTree(const Dataset &dataset, uint64_t nodeAddress, uint32_t depth, ChunkContext *context) const;
    Status processChunk(const Dataset &dataset, uint64_t keyOffset, uint64_t childAddress, ChunkContext *context) const;

    const uint8_t *data_ = nullptr;
    uint64_t size_ = 0;
    uint64_t base_ = 0;
    uint32_t offsetSize_ = 8;
    uint32_t lengthSize_ = 8;
    uint64_t rootAddress_ = 0;
    NothrowArray<Link> links_;
    NothrowArray<char> names_;
    uint32_t linkCount_ = 0;
    uint32_t nameBytes_ = 0;
};

}  // namespace n60::hdf5
