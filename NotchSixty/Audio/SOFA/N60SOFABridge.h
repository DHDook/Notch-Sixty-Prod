#ifndef N60SOFABridge_h
#define N60SOFABridge_h

// E21 S12 part 6 and G66b: the document type, validation, accessors and the HDF5/AES69 decode are core C++ (n60/sofa.h). This
// header keeps only the macOS entry points that read a user-selected file into memory and hand the bytes to the core reader.

#include <stddef.h>

#include "n60/sofa.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Reads and decodes the file at `path` (size-limited) and returns a validated document, or NULL with `status` set.
N60SOFADocument * _Nullable N60SOFADocumentOpen(
    const char * _Nonnull path,
    N60SOFAStatus * _Nullable status
);

/// Decodes a SOFA file already in memory (caller-supplied buffer; the decoder does not retain it).
N60SOFADocument * _Nullable N60SOFADocumentOpenBuffer(
    const void * _Nonnull data,
    size_t size,
    N60SOFAStatus * _Nullable status
);

#ifdef __cplusplus
}
#endif

#endif
