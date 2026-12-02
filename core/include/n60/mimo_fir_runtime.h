#ifndef N60MIMOFIRRuntime_h
#define N60MIMOFIRRuntime_h

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_MIMO_FIR_MAX_CHANNELS 4u
#define N60_MIMO_FIR_PARTITION_FRAMES 256u
#define N60_MIMO_FIR_FFT_SIZE (N60_MIMO_FIR_PARTITION_FRAMES * 2u)
#define N60_MIMO_FIR_MAX_TAPS 4096u
#define N60_MIMO_FIR_MAX_PARTITIONS     (N60_MIMO_FIR_MAX_TAPS / N60_MIMO_FIR_PARTITION_FRAMES)

typedef struct {
    float real;
    float imaginary;
} N60MIMOFIRComplex;

typedef struct N60MIMOFIRProgram N60MIMOFIRProgram;
typedef struct N60MIMOFIRRuntime N60MIMOFIRRuntime;

typedef struct {
    bool prepared;
    uint32_t channelCount;
    uint32_t tapCount;
    uint32_t partitionCount;
    uint32_t engineLatencyFrames;
    uint32_t declaredLatencyFrames;
    uint64_t kernelBytes;
    uint64_t runtimeHistoryBytes;
} N60MIMOFIRProgramInfo;


struct N60MIMOFIRProgram {
    uint32_t channelCount;
    uint32_t tapCount;
    uint32_t partitionCount;
    uint32_t declaredLatencyFrames;
    N60MIMOFIRComplex * _Nullable kernels;
};

struct N60MIMOFIRRuntime {
    const N60MIMOFIRProgram * _Nonnull program;
    uint16_t bitReverse[N60_MIMO_FIR_FFT_SIZE];
    N60MIMOFIRComplex twiddles[N60_MIMO_FIR_FFT_SIZE / 2u];
    float inputBlock[N60_MIMO_FIR_MAX_CHANNELS][N60_MIMO_FIR_PARTITION_FRAMES];
    float outputBlock[N60_MIMO_FIR_MAX_CHANNELS][N60_MIMO_FIR_PARTITION_FRAMES];
    float overlap[N60_MIMO_FIR_MAX_CHANNELS][N60_MIMO_FIR_PARTITION_FRAMES];
    uint32_t fill;
    uint32_t historyWritePartition;
    N60MIMOFIRComplex * _Nullable history;
    N60MIMOFIRComplex scratch[N60_MIMO_FIR_FFT_SIZE];
    N60MIMOFIRComplex accumulator[N60_MIMO_FIR_FFT_SIZE];
};

size_t N60MIMOFIRTapOffset(
    uint32_t channelCount,
    uint32_t tapCount,
    uint32_t output,
    uint32_t input,
    uint32_t tap
);

N60MIMOFIRComplex N60MIMOFIRComplexMultiply(
    N60MIMOFIRComplex lhs,
    N60MIMOFIRComplex rhs
);

void N60MIMOFIRInitializeFFTTable(
    uint16_t * _Nonnull bitReverse,
    N60MIMOFIRComplex * _Nonnull twiddles
);

void N60MIMOFIRTransform(
    N60MIMOFIRComplex * _Nonnull values,
    bool inverse,
    const uint16_t * _Nonnull bitReverse,
    const N60MIMOFIRComplex * _Nonnull twiddles
);

size_t N60MIMOFIRKernelOffset(
    const N60MIMOFIRProgram * _Nonnull program,
    uint32_t output,
    uint32_t input,
    uint32_t partition,
    uint32_t bin
);

size_t N60MIMOFIRHistoryOffset(
    const N60MIMOFIRProgram * _Nonnull program,
    uint32_t input,
    uint32_t partition,
    uint32_t bin
);

/// Control-plane only. Taps are flattened [output][input][tap]. The returned
/// object is immutable and may be shared with exactly one prepared runtime at a
/// time. Creation performs allocation, trigonometry and FFT preparation.
N60MIMOFIRProgram * _Nullable N60MIMOFIRProgramCreate(
    uint32_t channelCount,
    const float * _Nonnull taps,
    uint32_t tapCount,
    uint32_t declaredLatencyFrames
);

void N60MIMOFIRProgramDestroy(
    N60MIMOFIRProgram * _Nullable program
);

N60MIMOFIRProgramInfo N60MIMOFIRProgramGetInfo(
    const N60MIMOFIRProgram * _Nullable program
);

/// Control-plane only.
N60MIMOFIRRuntime * _Nullable N60MIMOFIRRuntimeCreate(
    const N60MIMOFIRProgram * _Nonnull program
);

void N60MIMOFIRRuntimeDestroy(
    N60MIMOFIRRuntime * _Nullable runtime
);

void N60MIMOFIRRuntimeReset(
    N60MIMOFIRRuntime * _Nullable runtime
);

bool N60MIMOFIRProcessBlock(
    N60MIMOFIRRuntime * _Nonnull runtime
);

/// Realtime-safe standalone reference runtime. No allocation, free, blocking
/// lock, logging, file/network I/O, trigonometry or filter construction.
bool N60MIMOFIRRuntimeProcessFrame(
    N60MIMOFIRRuntime * _Nonnull runtime,
    const float * _Nonnull input,
    float * _Nonnull output
);

#ifdef __cplusplus
}
#endif

#endif

