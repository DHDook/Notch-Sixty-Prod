#include "n60/sofa.h"

#include <math.h>
#include <new>
#include <stddef.h>
#include <string.h>

namespace {

constexpr uint32_t kMaxMeasurements = 131072u;
constexpr uint32_t kMaxReceivers = 32u;
constexpr uint32_t kMaxEmitters = 64u;
constexpr uint32_t kMaxTaps = 65536u;
constexpr uint64_t kMaxIrValues = 64ull * 1024ull * 1024ull;

bool safeMultiply(uint64_t lhs, uint64_t rhs, uint64_t *result) {
    if (result == nullptr) return false;
    if (lhs != 0u && rhs > UINT64_MAX / lhs) return false;
    *result = lhs * rhs;
    return true;
}

bool compactDimensions(const N60SOFAArray &array, char *result, size_t capacity) {
    if (result == nullptr || capacity < 2u || array.dimensionList == nullptr) return false;
    size_t count = 0u;
    for (const char *source = array.dimensionList; *source != '\0'; ++source) {
        const char value = *source;
        if (value != 'M' && value != 'R' && value != 'E' && value != 'N' && value != 'I' && value != 'C') continue;
        if (count + 1u >= capacity) return false;
        result[count++] = value;
    }
    if (count == 0u) return false;
    result[count] = '\0';
    return true;
}

bool arrayPresent(const N60SOFAArray &array) { return array.values != nullptr && array.elements != 0u; }

}  // namespace

struct N60SOFADocument {
    N60SOFAInput input;
    double sampleRate;
    bool emitterDependent;
};

namespace {

uint64_t dimensionSize(const N60SOFAInput &in, char dimension) {
    switch (dimension) {
        case 'M': return in.dimM;
        case 'R': return in.dimR;
        case 'E': return in.dimE;
        case 'N': return in.dimN;
        case 'C': return 3u;
        case 'I': return 1u;
        default: return 0u;
    }
}

bool arrayIndex(const N60SOFAInput &in, const N60SOFAArray &array, uint32_t measurement, uint32_t receiver, uint32_t emitter,
                uint32_t sample, uint32_t coordinate, uint64_t *index) {
    if (index == nullptr) return false;
    char dimensions[16] = {};
    if (!compactDimensions(array, dimensions, sizeof(dimensions))) return false;

    uint64_t offset = 0u;
    for (size_t position = 0u; dimensions[position] != '\0'; ++position) {
        const char dimension = dimensions[position];
        const uint64_t size = dimensionSize(in, dimension);
        if (size == 0u) return false;
        uint64_t value = 0u;
        switch (dimension) {
            case 'M': value = measurement; break;
            case 'R': value = receiver; break;
            case 'E': value = emitter; break;
            case 'N': value = sample; break;
            case 'C': value = coordinate; break;
            case 'I': value = 0u; break;
            default: return false;
        }
        if (value >= size) return false;
        uint64_t multiplied = 0u;
        if (!safeMultiply(offset, size, &multiplied) || multiplied > UINT64_MAX - value) return false;
        offset = multiplied + value;
    }
    if (offset >= array.elements) return false;
    *index = offset;
    return true;
}

bool copyCoordinate(const N60SOFAInput &in, const N60SOFAArray &array, uint32_t measurement, uint32_t receiver, uint32_t emitter,
                    const double *fallback, double *outXYZ) {
    if (outXYZ == nullptr) return false;
    if (!arrayPresent(array)) {
        if (fallback == nullptr) return false;
        outXYZ[0] = fallback[0];
        outXYZ[1] = fallback[1];
        outXYZ[2] = fallback[2];
        return true;
    }
    for (uint32_t coordinate = 0u; coordinate < 3u; ++coordinate) {
        uint64_t index = 0u;
        if (!arrayIndex(in, array, measurement, receiver, emitter, 0u, coordinate, &index)) return false;
        const double value = (double)array.values[index];
        if (!isfinite(value)) return false;
        outXYZ[coordinate] = value;
    }
    return true;
}

bool readScalar(const N60SOFAInput &in, const N60SOFAArray &array, uint32_t measurement, uint32_t receiver, uint32_t emitter,
                double *value) {
    if (value == nullptr || !arrayPresent(array)) return false;
    uint64_t index = 0u;
    if (!arrayIndex(in, array, measurement, receiver, emitter, 0u, 0u, &index)) return false;
    const double result = (double)array.values[index];
    if (!isfinite(result)) return false;
    *value = result;
    return true;
}

bool validateIRShape(const N60SOFAInput &in, bool emitterDependent) {
    if (in.dataIR.values == nullptr) return false;
    uint64_t expected = in.dimM;
    if (!safeMultiply(expected, in.dimR, &expected)) return false;
    if (emitterDependent && !safeMultiply(expected, in.dimE, &expected)) return false;
    if (!safeMultiply(expected, in.dimN, &expected)) return false;
    return expected == in.dataIR.elements && expected <= kMaxIrValues;
}

N60SOFAStatus validate(N60SOFADocument &document) {
    const N60SOFAInput &in = document.input;
    if (in.attribute == nullptr) return N60SOFAStatusInvalidArgument;
    const char *dataType = in.attribute(in.context, "DataType");
    if (dataType == nullptr) return N60SOFAStatusUnsupportedDataType;
    if (strcmp(dataType, "FIR") == 0) {
        document.emitterDependent = false;
    } else if (strcmp(dataType, "FIR-E") == 0) {
        document.emitterDependent = true;
    } else {
        return N60SOFAStatusUnsupportedDataType;
    }

    if (in.dimI != 1u || in.dimC != 3u || in.dimM == 0u || in.dimR == 0u || in.dimE == 0u || in.dimN == 0u) return N60SOFAStatusInvalidDimensions;
    if (in.dimM > kMaxMeasurements || in.dimR > kMaxReceivers || in.dimE > kMaxEmitters || in.dimN > kMaxTaps) return N60SOFAStatusResourceLimit;
    if (!validateIRShape(in, document.emitterDependent)) return N60SOFAStatusInvalidArrayShape;
    {  // G66a: the DIMENSION_LIST must let every impulse response be addressed, so a damaged or missing list is rejected here
        uint64_t last = 0u;
        const uint32_t lastEmitter = document.emitterDependent ? in.dimE - 1u : 0u;
        if (!arrayIndex(in, in.dataIR, in.dimM - 1u, in.dimR - 1u, lastEmitter, in.dimN - 1u, 0u, &last) || last + 1u != in.dataIR.elements) {
            return N60SOFAStatusInvalidArrayShape;
        }
    }

    double sampleRate = 0.0;
    if (!readScalar(in, in.dataSamplingRate, 0u, 0u, 0u, &sampleRate) || !isfinite(sampleRate) || sampleRate <= 0.0) {
        return N60SOFAStatusInvalidSamplingRate;
    }
    for (uint32_t measurement = 1u; measurement < in.dimM; ++measurement) {
        double current = sampleRate;
        if (in.dataSamplingRate.elements > 1u) {
            if (!readScalar(in, in.dataSamplingRate, measurement, 0u, 0u, &current)) return N60SOFAStatusInvalidSamplingRate;
        }
        const double tolerance = 1.0e-9 * fmax(1.0, fabs(sampleRate));
        if (!isfinite(current) || fabs(current - sampleRate) > tolerance) return N60SOFAStatusInconsistentSamplingRate;
    }
    document.sampleRate = sampleRate;

    for (uint64_t index = 0u; index < in.dataIR.elements; ++index) {
        if (!isfinite(in.dataIR.values[index])) return N60SOFAStatusNonFiniteData;
    }
    for (uint64_t index = 0u; index < in.dataDelay.elements && in.dataDelay.values != nullptr; ++index) {
        if (!isfinite(in.dataDelay.values[index])) return N60SOFAStatusNonFiniteData;
    }
    return N60SOFAStatusOK;
}

void setStatus(N60SOFAStatus *status, N60SOFAStatus value) {
    if (status != nullptr) *status = value;
}

}  // namespace

extern "C" {

N60SOFADocument *N60SOFADocumentCreate(const N60SOFAInput *input, N60SOFAStatus *status) {
    setStatus(status, N60SOFAStatusInvalidArgument);
    if (input == nullptr) return nullptr;
    N60SOFADocument *document = new (std::nothrow) N60SOFADocument{};
    if (document == nullptr) {
        setStatus(status, N60SOFAStatusResourceLimit);
        return nullptr;
    }
    document->input = *input;
    const N60SOFAStatus validation = validate(*document);
    if (validation != N60SOFAStatusOK) {
        delete document;  // the caller keeps ownership of the input on failure
        setStatus(status, validation);
        return nullptr;
    }
    setStatus(status, N60SOFAStatusOK);
    return document;
}

void N60SOFADocumentDestroy(N60SOFADocument *document) {
    if (document == nullptr) return;
    if (document->input.release != nullptr) document->input.release(document->input.context);
    delete document;
}

bool N60SOFADocumentGetMetadata(const N60SOFADocument *document, N60SOFAMetadata *metadata) {
    if (document == nullptr || metadata == nullptr) return false;
    metadata->measurementCount = document->input.dimM;
    metadata->receiverCount = document->input.dimR;
    metadata->emitterCount = document->input.dimE;
    metadata->tapCount = document->input.dimN;
    metadata->sampleRate = document->sampleRate;
    metadata->emitterDependent = document->emitterDependent;
    return true;
}

const char *N60SOFADocumentGetAttribute(const N60SOFADocument *document, const char *name) {
    if (document == nullptr || name == nullptr) return nullptr;
    return document->input.attribute(document->input.context, name);
}

bool N60SOFADocumentCopyListenerPosition(const N60SOFADocument *document, uint32_t measurement, double *outXYZ) {
    static const double fallback[3] = {0.0, 0.0, 0.0};
    if (document == nullptr || measurement >= document->input.dimM) return false;
    return copyCoordinate(document->input, document->input.listenerPosition, measurement, 0u, 0u, fallback, outXYZ);
}

bool N60SOFADocumentCopyListenerView(const N60SOFADocument *document, uint32_t measurement, double *outXYZ) {
    static const double fallback[3] = {1.0, 0.0, 0.0};
    if (document == nullptr || measurement >= document->input.dimM) return false;
    return copyCoordinate(document->input, document->input.listenerView, measurement, 0u, 0u, fallback, outXYZ);
}

bool N60SOFADocumentCopyListenerUp(const N60SOFADocument *document, uint32_t measurement, double *outXYZ) {
    static const double fallback[3] = {0.0, 0.0, 1.0};
    if (document == nullptr || measurement >= document->input.dimM) return false;
    return copyCoordinate(document->input, document->input.listenerUp, measurement, 0u, 0u, fallback, outXYZ);
}

bool N60SOFADocumentCopySourcePosition(const N60SOFADocument *document, uint32_t measurement, double *outXYZ) {
    if (document == nullptr || measurement >= document->input.dimM) return false;
    return copyCoordinate(document->input, document->input.sourcePosition, measurement, 0u, 0u, nullptr, outXYZ);
}

bool N60SOFADocumentCopyReceiverPosition(const N60SOFADocument *document, uint32_t measurement, uint32_t receiver, double *outXYZ) {
    if (document == nullptr || measurement >= document->input.dimM || receiver >= document->input.dimR) return false;
    return copyCoordinate(document->input, document->input.receiverPosition, measurement, receiver, 0u, nullptr, outXYZ);
}

bool N60SOFADocumentCopyEmitterPosition(const N60SOFADocument *document, uint32_t measurement, uint32_t emitter, double *outXYZ) {
    static const double fallback[3] = {0.0, 0.0, 0.0};
    if (document == nullptr || measurement >= document->input.dimM || emitter >= document->input.dimE) return false;
    return copyCoordinate(document->input, document->input.emitterPosition, measurement, 0u, emitter, fallback, outXYZ);
}

bool N60SOFADocumentGetDelaySamples(const N60SOFADocument *document, uint32_t measurement, uint32_t receiver, uint32_t emitter,
                                    double *delaySamples) {
    if (document == nullptr || delaySamples == nullptr || measurement >= document->input.dimM || receiver >= document->input.dimR
        || emitter >= document->input.dimE) {
        return false;
    }
    if (!arrayPresent(document->input.dataDelay)) {
        *delaySamples = 0.0;
        return true;
    }
    return readScalar(document->input, document->input.dataDelay, measurement, receiver, emitter, delaySamples);
}

bool N60SOFADocumentCopyImpulseResponse(const N60SOFADocument *document, uint32_t measurement, uint32_t receiver, uint32_t emitter,
                                        float *destination, uint32_t capacity) {
    if (document == nullptr || destination == nullptr || measurement >= document->input.dimM || receiver >= document->input.dimR
        || emitter >= document->input.dimE || capacity < document->input.dimN) {
        return false;
    }
    if (!document->emitterDependent && emitter != 0u) return false;
    for (uint32_t sample = 0u; sample < document->input.dimN; ++sample) {
        uint64_t index = 0u;
        if (!arrayIndex(document->input, document->input.dataIR, measurement, receiver, emitter, sample, 0u, &index)) return false;
        const float value = document->input.dataIR.values[index];
        if (!isfinite(value)) return false;
        destination[sample] = value;
    }
    return true;
}

const char *N60SOFAStatusDescription(N60SOFAStatus status) {
    switch (status) {
        case N60SOFAStatusOK: return "SOFA file loaded successfully.";
        case N60SOFAStatusInvalidArgument: return "SOFA importer received an invalid argument.";
        case N60SOFAStatusFileTooLarge: return "SOFA file exceeds the importer file-size limit.";
        case N60SOFAStatusParseFailed: return "SOFA/HDF file could not be decoded.";
        case N60SOFAStatusUnsupportedDataType: return "SOFA data type is not a supported FIR representation.";
        case N60SOFAStatusInvalidDimensions: return "SOFA dimensions are missing or invalid.";
        case N60SOFAStatusResourceLimit: return "SOFA dimensions exceed importer resource limits.";
        case N60SOFAStatusInvalidSamplingRate: return "SOFA sampling rate is invalid.";
        case N60SOFAStatusInconsistentSamplingRate: return "SOFA measurements do not use one consistent sampling rate.";
        case N60SOFAStatusInvalidArrayShape: return "SOFA array dimensions do not match the declared FIR dimensions.";
        case N60SOFAStatusNonFiniteData: return "SOFA file contains non-finite FIR or delay data.";
        default: return "SOFA import failed.";
    }
}

// E21 S15 part 3d (G98): the importer's delay bake, moved from NativeSOFAImporter.swift. Lanczos-windowed sinc
// interpolation (public: Duchon 1979, "Lanczos filtering in one and two dimensions"), weights normalised to unit DC
// gain. Written as a gather over the output so no scratch buffer is needed; each output sample adds its terms in the
// same order the former scatter loop did (ascending input index, so descending tap offset), in double.
namespace {
double n60SOFASinc(double x) {
    if (fabs(x) < 1.0e-12) return 1;
    const double angle = 3.14159265358979323846 * x;
    return sin(angle) / angle;
}
double n60SOFALanczos(double x, uint32_t radius) {
    const double a = static_cast<double>(radius);
    const double magnitude = fabs(x);
    if (magnitude < 1.0e-12) return 1;
    if (magnitude >= a) return 0;
    return n60SOFASinc(x) * n60SOFASinc(x / a);
}
constexpr uint32_t kN60SOFAMaxBakeRadius = 64;
}  // namespace

int32_t N60SOFABakeDelay(const float *input, uint64_t input_count, double delay_samples, uint32_t radius,
                         uint32_t common_lead, double integer_tolerance, float *output, uint64_t output_count) {
    if (!isfinite(delay_samples) || delay_samples < 0) return N60_SOFA_BAKE_INVALID_DELAY;
    if ((input == nullptr && input_count > 0) || (output == nullptr && output_count > 0)) return N60_SOFA_BAKE_INVALID_DELAY;
    if (input_count > (uint64_t{1} << 40) || output_count > (uint64_t{1} << 40)) return N60_SOFA_BAKE_TOO_LONG;
    for (uint64_t i = 0; i < output_count; ++i) output[i] = 0;
    const double rounded = round(delay_samples);
    if (fabs(delay_samples - rounded) <= integer_tolerance) {
        if (rounded > 1.0e12) return N60_SOFA_BAKE_TOO_LONG;
        const uint64_t shift = static_cast<uint64_t>(rounded) + common_lead;
        if (shift + input_count > output_count) return N60_SOFA_BAKE_TOO_LONG;
        for (uint64_t i = 0; i < input_count; ++i) {
            if (!isfinite(input[i])) return N60_SOFA_BAKE_NON_FINITE;
            output[shift + i] = input[i];
        }
        return N60_SOFA_BAKE_OK;
    }
    if (radius == 0 || radius > kN60SOFAMaxBakeRadius || delay_samples > 1.0e12) return N60_SOFA_BAKE_INVALID_DELAY;
    const int64_t integer = static_cast<int64_t>(floor(delay_samples));
    const double fraction = delay_samples - static_cast<double>(integer);
    const int64_t first = -static_cast<int64_t>(radius) + 1;  // tap offsets first ... radius
    const uint32_t taps = 2 * radius;
    double weights[2 * kN60SOFAMaxBakeRadius];
    double sum = 0;
    for (uint32_t t = 0; t < taps; ++t) {
        weights[t] = n60SOFALanczos(static_cast<double>(first + t) - fraction, radius);
        sum += weights[t];
    }
    if (!isfinite(sum) || fabs(sum) <= 1.0e-12) return N60_SOFA_BAKE_INVALID_DELAY;
    for (uint32_t t = 0; t < taps; ++t) weights[t] /= sum;
    const int64_t base = integer + static_cast<int64_t>(common_lead);
    for (uint64_t j = 0; j < output_count; ++j) {
        double acc = 0;
        for (int64_t t = static_cast<int64_t>(taps) - 1; t >= 0; --t) {
            const int64_t source = static_cast<int64_t>(j) - base - (first + t);
            if (source < 0 || static_cast<uint64_t>(source) >= input_count) continue;
            acc += static_cast<double>(input[source]) * weights[t];
        }
        if (!isfinite(acc)) return N60_SOFA_BAKE_NON_FINITE;
        output[j] = static_cast<float>(acc);
    }
    return N60_SOFA_BAKE_OK;
}

}  // extern "C"
