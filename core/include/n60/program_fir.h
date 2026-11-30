#ifndef N60_PROGRAM_FIR_H
#define N60_PROGRAM_FIR_H

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "n60/program_layout.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_PROGRAM_FIR_INACTIVE_ORDINAL UINT32_MAX
/// Partition size and FFT size of the uniformly partitioned program FIR. Equal to the stereo convolver's
/// N60_PROGRAM_FIR_PARTITION_FRAMES (N60LiveNChannelBridge.h asserts it); the core does not include the app header.
#define N60_PROGRAM_FIR_PARTITION_FRAMES 256u
#define N60_PROGRAM_FIR_FFT_SIZE (N60_PROGRAM_FIR_PARTITION_FRAMES * 2u)
// The semantic program FIR is a separate uniformly partitioned runtime that
// preallocates per program channel, so it keeps its own smaller tap budget,
// independent of the stereo non-uniform convolver's maximum.
#define N60_PROGRAM_FIR_MAX_TAPS 32768u
#define N60_PROGRAM_FIR_MAX_PARTITIONS (N60_PROGRAM_FIR_MAX_TAPS / N60_PROGRAM_FIR_PARTITION_FRAMES)

typedef struct {
    float real;
    float imaginary;
} N60ProgramFIRComplex;

typedef struct N60ProgramFIRProgram N60ProgramFIRProgram;
typedef struct N60ProgramFIRRuntime N60ProgramFIRRuntime;

typedef struct {
    bool prepared;
    uint32_t channelCount;
    uint32_t activeChannelMask;
    uint32_t activeChannelCount;
    uint32_t tapCount;
    uint32_t partitionCount;
    uint32_t engineLatencyFrames;
    uint32_t declaredLatencyFrames;
    uint64_t kernelBytes;
    uint64_t runtimeHistoryBytes;
} N60ProgramFIRProgramInfo;

struct N60ProgramFIRProgram {
    uint32_t channelCount;
    uint32_t activeChannelMask;
    uint32_t activeChannelCount;
    uint32_t tapCount;
    uint32_t partitionCount;
    uint32_t declaredLatencyFrames;
    uint32_t activeOrdinalForChannel[N60_MAX_PROGRAM_CHANNELS];
    N60ProgramFIRComplex * _Nullable kernels;
};

struct N60ProgramFIRRuntime {
    const N60ProgramFIRProgram * _Nonnull program;
    uint16_t bitReverse[N60_PROGRAM_FIR_FFT_SIZE];
    N60ProgramFIRComplex twiddles[N60_PROGRAM_FIR_FFT_SIZE / 2u];
    float inputBlock[N60_MAX_PROGRAM_CHANNELS][N60_PROGRAM_FIR_PARTITION_FRAMES];
    float outputBlock[N60_MAX_PROGRAM_CHANNELS][N60_PROGRAM_FIR_PARTITION_FRAMES];
    float overlap[N60_MAX_PROGRAM_CHANNELS][N60_PROGRAM_FIR_PARTITION_FRAMES];
    uint32_t fill;
    uint32_t historyWritePartition;
    N60ProgramFIRComplex * _Nullable history;
    N60ProgramFIRComplex scratch[N60_PROGRAM_FIR_FFT_SIZE];
    N60ProgramFIRComplex accumulator[N60_PROGRAM_FIR_FFT_SIZE];
};

uint32_t N60ProgramFIRPopCount(uint32_t value);

uint32_t N60ProgramFIRValidChannelMask(uint32_t channelCount);

bool N60ProgramFIRProgramInfoIsValid(
    N60ProgramFIRProgramInfo info
);

bool N60ProgramFIRProgramInfoEqual(
    N60ProgramFIRProgramInfo lhs,
    N60ProgramFIRProgramInfo rhs
);

N60ProgramFIRComplex N60ProgramFIRComplexMultiply(
    N60ProgramFIRComplex lhs,
    N60ProgramFIRComplex rhs
);

void N60ProgramFIRInitializeFFTTable(
    uint16_t * _Nonnull bitReverse,
    N60ProgramFIRComplex * _Nonnull twiddles
);

void N60ProgramFIRTransform(
    N60ProgramFIRComplex * _Nonnull values,
    bool inverse,
    const uint16_t * _Nonnull bitReverse,
    const N60ProgramFIRComplex * _Nonnull twiddles
);

size_t N60ProgramFIRKernelOffset(
    const N60ProgramFIRProgram * _Nonnull program,
    uint32_t activeOrdinal,
    uint32_t partition,
    uint32_t bin
);

size_t N60ProgramFIRHistoryOffset(
    const N60ProgramFIRProgram * _Nonnull program,
    uint32_t activeOrdinal,
    uint32_t partition,
    uint32_t bin
);

/// Control-plane only (allocates). Taps are flattened [active channel in ascending program-channel order][tap].
/// Only channels in activeChannelMask get a kernel/history path; inactive channels pass through unfiltered, so the
/// lane graph's upstream-latency contract must delay them to the maximum active FIR latency.
/// Latency: engineLatencyFrames (256) plus declaredLatencyFrames. Any sample rate. Up to 32 program channels.
N60ProgramFIRProgram * _Nullable
N60ProgramFIRProgramCreate(
    uint32_t channelCount,
    uint32_t activeChannelMask,
    const float * _Nonnull taps,
    uint32_t tapCount,
    uint32_t declaredLatencyFrames
);

void N60ProgramFIRProgramDestroy(
    N60ProgramFIRProgram * _Nullable program
);

N60ProgramFIRProgramInfo
N60ProgramFIRProgramGetInfo(
    const N60ProgramFIRProgram * _Nullable program
);

/// Control-plane only (allocates the spectral history).
N60ProgramFIRRuntime * _Nullable
N60ProgramFIRRuntimeCreate(
    const N60ProgramFIRProgram * _Nonnull program
);

void N60ProgramFIRRuntimeDestroy(
    N60ProgramFIRRuntime * _Nullable runtime
);

/// Clears block, overlap and spectral history. Call with the render path stopped.
void N60ProgramFIRRuntimeReset(
    N60ProgramFIRRuntime * _Nullable runtime
);

bool N60ProgramFIRProcessBlock(
    N60ProgramFIRRuntime * _Nonnull runtime
);

/// Realtime-safe standalone sparse diagonal FIR stage. Active channels run their prepared FIR; inactive channels pass
/// through immediately. A live-graph integration must configure the lane upstream-processing latency for active
/// channels. No allocation, locks, logging, trigonometry, filter design or I/O. Non-finite input is sanitized to zero.
bool N60ProgramFIRRuntimeProcessFrame(
    N60ProgramFIRRuntime * _Nonnull runtime,
    const float * _Nonnull input,
    float * _Nonnull output
);

#ifdef __cplusplus
}
#endif

#endif
