#include "N60SOFABridge.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

// E21 S12 G66b: the decode is the core's own reader (N60SOFADocumentCreateFromBuffer: in-house inflate and HDF5 subset reader).
// This file only gets the bytes: it applies the file-size limit, reads the user-selected file into memory and hands it over.
// Control thread only (import); never called from an audio callback.

#define N60_SOFA_MAX_FILE_BYTES (512ull * 1024ull * 1024ull)

N60SOFADocument *N60SOFADocumentOpenBuffer(const void *data, size_t size, N60SOFAStatus *status) {
    if (status != NULL) *status = N60SOFAStatusInvalidArgument;
    if (data == NULL || size == 0u) return NULL;
    if ((uint64_t)size > N60_SOFA_MAX_FILE_BYTES) {
        if (status != NULL) *status = N60SOFAStatusFileTooLarge;
        return NULL;
    }
    return N60SOFADocumentCreateFromBuffer((const uint8_t *)data, (uint64_t)size, status);
}

N60SOFADocument *N60SOFADocumentOpen(const char *path, N60SOFAStatus *status) {
    if (status != NULL) *status = N60SOFAStatusInvalidArgument;
    if (path == NULL || path[0] == '\0') return NULL;

    struct stat fileInfo;
    if (stat(path, &fileInfo) != 0 || fileInfo.st_size <= 0) {
        if (status != NULL) *status = N60SOFAStatusParseFailed;
        return NULL;
    }
    if ((uint64_t)fileInfo.st_size > N60_SOFA_MAX_FILE_BYTES) {
        if (status != NULL) *status = N60SOFAStatusFileTooLarge;
        return NULL;
    }

    const size_t size = (size_t)fileInfo.st_size;
    uint8_t *bytes = (uint8_t *)malloc(size);
    if (bytes == NULL) {
        if (status != NULL) *status = N60SOFAStatusResourceLimit;
        return NULL;
    }
    FILE *file = fopen(path, "rb");
    const size_t got = file != NULL ? fread(bytes, 1u, size, file) : 0u;
    if (file != NULL) fclose(file);
    if (got != size) {
        free(bytes);
        if (status != NULL) *status = N60SOFAStatusParseFailed;
        return NULL;
    }
    N60SOFADocument *document = N60SOFADocumentCreateFromBuffer(bytes, (uint64_t)size, status);
    free(bytes);  // the document owns its decoded copy; the file bytes are not retained
    return document;
}
