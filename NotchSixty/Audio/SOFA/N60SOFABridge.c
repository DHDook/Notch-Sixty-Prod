#include "N60SOFABridge.h"

#include "Vendor/libmysofa/hrtf/mysofa.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define N60_SOFA_MAX_FILE_BYTES (512ull * 1024ull * 1024ull)

static const char *N60SOFAAttribute(void *context, const char *name) {
    struct MYSOFA_HRTF *hrtf = (struct MYSOFA_HRTF *)context;
    return mysofa_getAttribute(hrtf->attributes, (char *)name);
}

static void N60SOFARelease(void *context) {
    mysofa_free((struct MYSOFA_HRTF *)context);
}

static N60SOFAArray N60SOFAWrapArray(const struct MYSOFA_ARRAY *array) {
    N60SOFAArray result = {0};
    result.values = array->values;
    result.elements = array->elements;
    result.dimensionList = mysofa_getAttribute(array->attributes, "DIMENSION_LIST");
    return result;
}

static N60SOFADocument *N60SOFADocumentFromHRTF(struct MYSOFA_HRTF *hrtf, N60SOFAStatus *status) {
    // Product code consumes a single canonical coordinate space.
    mysofa_tocartesian(hrtf);

    N60SOFAInput input = {0};
    input.dimM = hrtf->M;
    input.dimR = hrtf->R;
    input.dimE = hrtf->E;
    input.dimN = hrtf->N;
    input.dimI = hrtf->I;
    input.dimC = hrtf->C;
    input.listenerPosition = N60SOFAWrapArray(&hrtf->ListenerPosition);
    input.receiverPosition = N60SOFAWrapArray(&hrtf->ReceiverPosition);
    input.sourcePosition = N60SOFAWrapArray(&hrtf->SourcePosition);
    input.emitterPosition = N60SOFAWrapArray(&hrtf->EmitterPosition);
    input.listenerUp = N60SOFAWrapArray(&hrtf->ListenerUp);
    input.listenerView = N60SOFAWrapArray(&hrtf->ListenerView);
    input.dataIR = N60SOFAWrapArray(&hrtf->DataIR);
    input.dataSamplingRate = N60SOFAWrapArray(&hrtf->DataSamplingRate);
    input.dataDelay = N60SOFAWrapArray(&hrtf->DataDelay);
    input.attribute = N60SOFAAttribute;
    input.release = N60SOFARelease;
    input.context = hrtf;

    N60SOFADocument *document = N60SOFADocumentCreate(&input, status);
    if (document == NULL) mysofa_free(hrtf);  // the core leaves ownership with us on failure
    return document;
}

N60SOFADocument *N60SOFADocumentOpenBuffer(const void *data, size_t size, N60SOFAStatus *status) {
    if (status != NULL) *status = N60SOFAStatusInvalidArgument;
    if (data == NULL || size == 0u) return NULL;
    if ((uint64_t)size > N60_SOFA_MAX_FILE_BYTES) {
        if (status != NULL) *status = N60SOFAStatusFileTooLarge;
        return NULL;
    }
    int parserStatus = 0;
    struct MYSOFA_HRTF *hrtf = mysofa_load_data((const char *)data, size, &parserStatus);
    if (hrtf == NULL || parserStatus != MYSOFA_OK) {
        mysofa_free(hrtf);
        if (status != NULL) *status = N60SOFAStatusParseFailed;
        return NULL;
    }
    return N60SOFADocumentFromHRTF(hrtf, status);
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

    int parserStatus = 0;
    struct MYSOFA_HRTF *hrtf = mysofa_load(path, &parserStatus);
    if (hrtf == NULL || parserStatus != MYSOFA_OK) {
        mysofa_free(hrtf);
        if (status != NULL) *status = N60SOFAStatusParseFailed;
        return NULL;
    }
    return N60SOFADocumentFromHRTF(hrtf, status);
}
