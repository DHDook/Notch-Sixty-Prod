#ifndef N60LoopbackRecorder_h
#define N60LoopbackRecorder_h

// E37 S4a: the loopback recorder of the device-offset measurement (macOS backend). An input-only IOProc on the chosen
// input device, no aggregate (the MeasurementInputMonitor pattern), copies two of the device's input channels into two
// preallocated buffers while armed. Both channels come from one device, so they share one converter clock and the input's
// own latency and drift cancel in the difference of the two arrivals.
//
// The window state is one 64-bit word, generation << 32 | frames written. Arm bumps the generation and zeroes the count;
// the callback publishes its progress with a compare-and-swap on the word it read, so a callback still in flight from a
// window that timed out cannot store its count into the next window.
//
// Realtime (AGENTS.md section 4). Allocation: Create and Destroy only. The IOProc is allocation-free, lock-free and makes
// no system call. Synchronisation: the control plane arms a window (new generation, count 0, then armed = 1, release); the
// IOProc is the only writer of the buffers, publishes the count with a compare-and-swap (release) and disarms itself when
// the window is full; the control plane reads frames [0, written) after an acquire load. Latency: none (capture only). Sample rate:
// the device's (any). Channels: two of the device's flattened input channels, 32-bit float streams. Reset: Arm.

#include <CoreAudio/CoreAudio.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct N60LoopbackRecorder {
    uint32_t channelA;                     // flattened input channel of loopback input A (the master's cable)
    uint32_t channelB;                     // input B (the satellite's cable)
    uint32_t capacityFrames;
    float * _Nullable a;
    float * _Nullable b;
    _Atomic uint32_t armed;
    _Atomic uint64_t window;               // generation << 32 | frames written in this window
    _Atomic uint64_t callbacks;
    _Atomic uint64_t missingChannelBlocks; // blocks whose buffers did not hold both channels (recorded as silence)
} N60LoopbackRecorder;

// Control plane. Null on a zero capacity, equal channels or failed allocation.
N60LoopbackRecorder * _Nullable N60LoopbackRecorderCreate(uint32_t capacityFrames, uint32_t channelA, uint32_t channelB);
void N60LoopbackRecorderDestroy(N60LoopbackRecorder * _Nullable recorder);
// Control plane: starts a new window (the whole capacity) from the next callback. Returns false while a window is still
// being written.
bool N60LoopbackRecorderArm(N60LoopbackRecorder * _Nonnull recorder);
// Control plane: stops the window early (the frames written so far stay readable).
void N60LoopbackRecorderDisarm(N60LoopbackRecorder * _Nonnull recorder);
// Any thread: frames of the current window written so far (acquire).
uint32_t N60LoopbackRecorderWritten(const N60LoopbackRecorder * _Nonnull recorder);
// Any thread: blocks whose buffers did not hold both channels (the recorded frames are then silence). Snapshot it at Arm:
// a change during the window means the input's channel layout changed.
uint64_t N60LoopbackRecorderMissingChannelBlocks(const N60LoopbackRecorder * _Nonnull recorder);
// Any thread: 1 while a window is being written.
uint32_t N60LoopbackRecorderArmed(const N60LoopbackRecorder * _Nonnull recorder);
uint64_t N60LoopbackRecorderCallbacks(const N60LoopbackRecorder * _Nonnull recorder);

// The input device's IOProc (clientData: the recorder).
OSStatus N60LoopbackRecorderIOProc(
    AudioDeviceID inDevice, const AudioTimeStamp * _Nonnull inNow, const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime, AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime, void * _Nullable inClientData);

#ifdef __cplusplus
}
#endif

#endif
