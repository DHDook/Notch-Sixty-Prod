// E21 S12 G66a: decodes an AES69 (SOFA) file from memory with the in-house HDF5 reader and hands the arrays to the portable
// document layer. Control thread only. Allocation: the decoded arrays (heap, nothrow) and the document. Untrusted input.
#include <new>
#include <string.h>

#include "n60/nothrow_array.hpp"
#include "n60/sofa.h"
#include "hdf5_reader.hpp"

namespace {

constexpr uint64_t kMaxFileBytes = 512ull * 1024ull * 1024ull;  // same limit as the macOS backend
constexpr uint64_t kMaxValues = 64ull * 1024ull * 1024ull;      // floats across every decoded variable (matches the document cap)
constexpr size_t kDimensionTextBytes = 16;

struct Variable {
    const char *name;
    N60SOFAArray N60SOFAInput::*slot;
};

const Variable kVariables[] = {
    {"ListenerPosition", &N60SOFAInput::listenerPosition}, {"ReceiverPosition", &N60SOFAInput::receiverPosition},
    {"SourcePosition", &N60SOFAInput::sourcePosition},     {"EmitterPosition", &N60SOFAInput::emitterPosition},
    {"ListenerUp", &N60SOFAInput::listenerUp},             {"ListenerView", &N60SOFAInput::listenerView},
    {"Data.IR", &N60SOFAInput::dataIR},                    {"Data.SamplingRate", &N60SOFAInput::dataSamplingRate},
    {"Data.Delay", &N60SOFAInput::dataDelay},
};
constexpr size_t kVariableCount = sizeof(kVariables) / sizeof(kVariables[0]);

struct Decoded {
    n60::NothrowArray<float> values[kVariableCount];
    char dimensions[kVariableCount][kDimensionTextBytes] = {};
    n60::hdf5::StringAttributes attributes;
};

const char *attributeLookup(void *context, const char *name) {
    return static_cast<const Decoded *>(context)->attributes.find(name);
}

void releaseDecoded(void *context) { delete static_cast<Decoded *>(context); }

N60SOFAStatus translate(n60::hdf5::Status status) {
    switch (status) {
        case n60::hdf5::Status::Ok: return N60SOFAStatusOK;
        case n60::hdf5::Status::UnsupportedType: return N60SOFAStatusUnsupportedDataType;
        case n60::hdf5::Status::Limit: return N60SOFAStatusResourceLimit;
        default: return N60SOFAStatusParseFailed;
    }
}

// The size of a dimension scale (a root dataset named after the dimension); 0 when absent.
n60::hdf5::Status dimensionSize(const n60::hdf5::File &file, const char *name, uint32_t fallback, uint32_t *size) {
    *size = fallback;
    uint64_t address = 0;
    if (file.findChild(name, &address) != n60::hdf5::Status::Ok) return n60::hdf5::Status::Ok;
    n60::hdf5::Dataset dataset;
    n60::hdf5::Status s = file.loadDataset(address, &dataset);
    if (s != n60::hdf5::Status::Ok) return s;
    const uint64_t count = dataset.space.rank == 0u ? 1u : dataset.space.dims[0];
    if (count > UINT32_MAX) return n60::hdf5::Status::Limit;
    *size = static_cast<uint32_t>(count);
    return n60::hdf5::Status::Ok;
}

n60::hdf5::Status decode(const uint8_t *data, uint64_t size, Decoded &decoded, N60SOFAInput &input) {
    using n60::hdf5::Status;
    n60::hdf5::File file;
    Status s = file.open(data, size);
    if (s != Status::Ok) return s;
    s = file.collectStringAttributes(file.rootAddress(), &decoded.attributes);
    if (s != Status::Ok) return s;

    input.dimI = 1u;
    input.dimC = 3u;
    const struct {
        const char *name;
        uint32_t *size;
        uint32_t fallback;
    } scales[] = {{"M", &input.dimM, 0u}, {"R", &input.dimR, 0u}, {"E", &input.dimE, 0u},
                  {"N", &input.dimN, 0u}, {"I", &input.dimI, 1u}, {"C", &input.dimC, 3u}};
    for (const auto &scale : scales) {
        s = dimensionSize(file, scale.name, scale.fallback, scale.size);
        if (s != Status::Ok) return s;
    }

    uint64_t budget = kMaxValues;
    for (size_t i = 0; i < kVariableCount; ++i) {
        uint64_t address = 0;
        if (file.findChild(kVariables[i].name, &address) != Status::Ok) continue;  // absent: the document layer decides
        n60::hdf5::Dataset dataset;
        s = file.loadDataset(address, &dataset);
        if (s != Status::Ok) return s;
        const uint64_t count = dataset.space.count;
        if (count > budget) return Status::Limit;
        budget -= count;
        if (count == 0u) continue;
        if (!decoded.values[i].allocate(static_cast<size_t>(count))) return Status::Limit;
        s = file.readFloats(dataset, decoded.values[i].data(), count);
        if (s != Status::Ok) return s;
        s = file.dimensionNames(address, decoded.dimensions[i], kDimensionTextBytes);
        if (s != Status::Ok) return s;
        N60SOFAArray &array = input.*(kVariables[i].slot);
        array.values = decoded.values[i].data();
        array.elements = count;
        array.dimensionList = decoded.dimensions[i][0] != '\0' ? decoded.dimensions[i] : nullptr;
    }
    return Status::Ok;
}

void setStatus(N60SOFAStatus *status, N60SOFAStatus value) {
    if (status != nullptr) *status = value;
}

}  // namespace

extern "C" N60SOFADocument *N60SOFADocumentCreateFromBuffer(const uint8_t *data, uint64_t size, N60SOFAStatus *status) {
    setStatus(status, N60SOFAStatusInvalidArgument);
    if (data == nullptr || size == 0u) return nullptr;
    if (size > kMaxFileBytes) {
        setStatus(status, N60SOFAStatusFileTooLarge);
        return nullptr;
    }
    Decoded *decoded = new (std::nothrow) Decoded();
    if (decoded == nullptr) {
        setStatus(status, N60SOFAStatusResourceLimit);
        return nullptr;
    }
    N60SOFAInput input{};
    const n60::hdf5::Status decoding = decode(data, size, *decoded, input);
    if (decoding != n60::hdf5::Status::Ok) {
        delete decoded;
        setStatus(status, translate(decoding));
        return nullptr;
    }
    input.attribute = &attributeLookup;
    input.release = &releaseDecoded;
    input.context = decoded;
    N60SOFADocument *document = N60SOFADocumentCreate(&input, status);
    if (document == nullptr) delete decoded;  // on failure the caller keeps ownership of the input
    return document;
}
