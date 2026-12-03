#ifndef N60_SOFA_H
#define N60_SOFA_H
/* E21 S12 part 6: the portable SOFA (AES69) reader. N60SOFADocumentCreateFromBuffer decodes a file from memory with the core's own reader (G66a, G66b); a backend may instead decode the HDF5 container itself
 * and hand the decoded arrays to N60SOFADocumentCreate through a caller-supplied N60SOFAInput. The document validates the shape, rates and finiteness and serves coordinates, delays and impulse
 * responses (positions are Cartesian: Type=spherical variables are converted on decode). Control plane only: never called from an audio callback.
 * Allocation: one small document object plus the decoded arrays. Latency: none.
 * Rates: any positive finite file rate. Channels: up to 32 receivers, 64 emitters. Reset: not applicable (immutable once created). */

#include <stdbool.h>
#include <stdint.h>

#if !defined(__clang__) && !defined(_Nullable)  /* nullability qualifiers are a clang extension; other compilers ignore them */
#define _Nullable
#define _Nonnull
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    N60SOFAStatusOK = 0,
    N60SOFAStatusInvalidArgument = 1,
    N60SOFAStatusFileTooLarge = 2,
    N60SOFAStatusParseFailed = 3,
    N60SOFAStatusUnsupportedDataType = 4,
    N60SOFAStatusInvalidDimensions = 5,
    N60SOFAStatusResourceLimit = 6,
    N60SOFAStatusInvalidSamplingRate = 7,
    N60SOFAStatusInconsistentSamplingRate = 8,
    N60SOFAStatusInvalidArrayShape = 9,
    N60SOFAStatusNonFiniteData = 10,
} N60SOFAStatus;

typedef struct N60SOFADocument N60SOFADocument;

typedef struct {
    uint32_t measurementCount;
    uint32_t receiverCount;
    uint32_t emitterCount;
    uint32_t tapCount;
    double sampleRate;
    bool emitterDependent;
} N60SOFAMetadata;

/// One decoded SOFA variable. `dimensionList` is the file's DIMENSION_LIST attribute text (for example "MRN"); letters other
/// than M, R, E, N, I, C are ignored. A variable with no values (NULL or zero elements) is absent.
typedef struct {
    const float * _Nullable values;
    uint64_t elements;
    const char * _Nullable dimensionList;
} N60SOFAArray;

/// Decoded file contents. The pointers must stay valid until `release` runs. Ownership passes to the document on a successful
/// create; on failure the caller keeps it (`release` is not called).
typedef struct {
    uint32_t dimM, dimR, dimE, dimN, dimI, dimC;  /* M, R, E, N, I, C of AES69 */
    N60SOFAArray listenerPosition, receiverPosition, sourcePosition, emitterPosition, listenerUp, listenerView;
    N60SOFAArray dataIR, dataSamplingRate, dataDelay;
    /// Looks up a global file attribute by name (for example "DataType"); returns NULL when absent. Required.
    const char * _Nullable (* _Nullable attribute)(void * _Nullable context, const char * _Nonnull name);
    /// Frees whatever backs the pointers above. May be NULL when nothing needs freeing.
    void (* _Nullable release)(void * _Nullable context);
    void * _Nullable context;
} N60SOFAInput;

/// Validates `input` and, on success, returns a document that owns it. Returns NULL and sets `status` otherwise.
N60SOFADocument * _Nullable N60SOFADocumentCreate(
    const N60SOFAInput * _Nullable input,
    N60SOFAStatus * _Nullable status
);

/// E21 S12 G66a: decodes an AES69 file held in memory (HDF5 container with deflate and shuffle filters, read by the core's own
/// reader, no third-party code) and validates it as above. `data` is only read during the call. Returns NULL and sets `status`
/// for a malformed, truncated, unsupported or oversized file; never crashes on untrusted bytes.
N60SOFADocument * _Nullable N60SOFADocumentCreateFromBuffer(
    const uint8_t * _Nullable data,
    uint64_t size,
    N60SOFAStatus * _Nullable status
);

void N60SOFADocumentDestroy(N60SOFADocument * _Nullable document);

bool N60SOFADocumentGetMetadata(const N60SOFADocument * _Nonnull document, N60SOFAMetadata * _Nonnull metadata);

const char * _Nullable N60SOFADocumentGetAttribute(const N60SOFADocument * _Nonnull document, const char * _Nonnull name);

bool N60SOFADocumentCopyListenerPosition(const N60SOFADocument * _Nonnull document, uint32_t measurement, double * _Nonnull outXYZ);
bool N60SOFADocumentCopyListenerView(const N60SOFADocument * _Nonnull document, uint32_t measurement, double * _Nonnull outXYZ);
bool N60SOFADocumentCopyListenerUp(const N60SOFADocument * _Nonnull document, uint32_t measurement, double * _Nonnull outXYZ);
bool N60SOFADocumentCopySourcePosition(const N60SOFADocument * _Nonnull document, uint32_t measurement, double * _Nonnull outXYZ);

bool N60SOFADocumentCopyReceiverPosition(
    const N60SOFADocument * _Nonnull document, uint32_t measurement, uint32_t receiver, double * _Nonnull outXYZ);

bool N60SOFADocumentCopyEmitterPosition(
    const N60SOFADocument * _Nonnull document, uint32_t measurement, uint32_t emitter, double * _Nonnull outXYZ);

bool N60SOFADocumentGetDelaySamples(
    const N60SOFADocument * _Nonnull document, uint32_t measurement, uint32_t receiver, uint32_t emitter,
    double * _Nonnull delaySamples);

bool N60SOFADocumentCopyImpulseResponse(
    const N60SOFADocument * _Nonnull document, uint32_t measurement, uint32_t receiver, uint32_t emitter,
    float * _Nonnull destination, uint32_t capacity);

const char * _Nonnull N60SOFAStatusDescription(N60SOFAStatus status);

#ifdef __cplusplus
}
#endif

#endif
