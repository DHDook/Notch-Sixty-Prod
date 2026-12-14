// E36 S3: see N60VirtualRingPump.h.
//
// Realtime documentation (AGENTS.md section 4):
//   Allocation: none in Process or the IOProc; the scratch is allocated in Create.
//   Synchronisation: none. The reader is owned by the DAC callback; the control plane reads counters relaxed.
//   Latency: the ring's prime level (default 1024 frames) plus whatever the bridge's startup gate adds.
//   Rates: any; the pump moves frames. Channels: the ring may carry 1 to 16; the pump reads `channels` of them (2 for the stereo bridge, the program layout's count for
//   the N-channel and binaural bridges), through the capture proc the session passes in.
//   Scratch is maxFrames*channels floats (the DAC buffer size); larger callbacks are chunked, so 384 kHz needs no more.
//   captureProc and outputProc are the bridges' own nonblocking IOProcs (contract, not checked by the compiler).
//   Processing-off forward (E36 S8): the control plane stores a target gain (negative: off) with a relaxed atomic store;
//   the DAC callback then reads the ring and writes the front pair to the output buffers itself, unprocessed, through
//   n60_vd_forward_mix (core), and never calls the bridge's procs. It leaves forward mode only after the gain has slewed to
//   zero, so Start and a volume change never click. Scratch for it is allocated in Create.
//   Reset: the reader re-primes on attach, epoch change and underrun; Destroy frees the scratch.
#include "N60VirtualRingPump.h"

#include <errno.h>
#include <stdatomic.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

int N60VirtualRingMapShm(const char *name, const void **base, size_t *bytes) {
    *base = NULL;
    *bytes = 0;
    const int fd = shm_open(name, O_RDONLY, 0);
    if (fd < 0) return errno;
    struct stat info;
    if (fstat(fd, &info) != 0) { const int e = errno; close(fd); return e; }
    if ((uint64_t)info.st_size < N60_VD_RING_BYTES) { close(fd); return EINVAL; }
    void *mapped = mmap(NULL, N60_VD_RING_BYTES, PROT_READ, MAP_SHARED, fd, 0);
    const int e = errno;
    close(fd);
    if (mapped == MAP_FAILED) return e;
    *base = mapped;
    *bytes = N60_VD_RING_BYTES;
    return 0;
}

void N60VirtualRingUnmap(const void *base, size_t bytes) {
    if (base != NULL && bytes > 0) munmap((void *)base, bytes);
}

struct N60VirtualRingPump {
    void *clientData;
    AudioDeviceIOProc captureProc;
    AudioDeviceIOProc outputProc;
    n60_vd_ring_reader reader;
    float *scratch;
    uint32_t maxFrames;
    uint32_t channels;
    _Atomic float forwardTarget;  /* < 0: not forwarding */
    n60_vd_forward forward;       /* DAC callback only */
    _Atomic float forwardApplied; /* mirror of forward.gain for the control thread */
    float forwardStep;
    float *forwardScratch;        /* maxFrames * 2 */
};

N60VirtualRingPump *N60VirtualRingPumpCreateWithProcs(
    void *clientData, AudioDeviceIOProc captureProc, AudioDeviceIOProc outputProc, uint32_t channels,
    const void *ringBase, size_t ringBytes, uint32_t primeFrames, uint32_t maxFrames
) {
    if (clientData == NULL || captureProc == NULL || outputProc == NULL || ringBase == NULL || maxFrames == 0
        || channels == 0 || channels > N60_VD_RING_MAX_CHANNELS) return NULL;
    N60VirtualRingPump *pump = (N60VirtualRingPump *)calloc(1, sizeof *pump);
    if (pump == NULL) return NULL;
    pump->scratch = (float *)calloc((size_t)maxFrames * channels, sizeof(float));
    pump->forwardScratch = (float *)calloc((size_t)maxFrames * 2u, sizeof(float));
    if (pump->scratch == NULL || pump->forwardScratch == NULL || n60_vd_ring_reader_attach(&pump->reader, ringBase, ringBytes, primeFrames) != N60_VD_OK) {
        free(pump->scratch);
        free(pump->forwardScratch);
        free(pump);
        return NULL;
    }
    atomic_init(&pump->forwardTarget, -1.0f);
    atomic_init(&pump->forwardApplied, 0.0f);
    n60_vd_forward_init(&pump->forward);
    pump->forwardStep = n60_vd_forward_step_per_frame(48000.0);
    pump->clientData = clientData;
    pump->captureProc = captureProc;
    pump->outputProc = outputProc;
    pump->maxFrames = maxFrames;
    pump->channels = channels;
    return pump;
}

N60VirtualRingPump *N60VirtualRingPumpCreate(
    N60RealtimeAudioBridge *bridge, const void *ringBase, size_t ringBytes, uint32_t primeFrames, uint32_t maxFrames
) {
    return N60VirtualRingPumpCreateWithProcs(
        bridge, N60CaptureIOProc, N60OutputIOProc, 2u, ringBase, ringBytes, primeFrames, maxFrames);
}

void N60VirtualRingPumpDestroy(N60VirtualRingPump *pump) {
    if (pump == NULL) return;
    free(pump->scratch);
    free(pump->forwardScratch);
    free(pump);
}

void N60VirtualRingPumpConfigureForward(N60VirtualRingPump *pump, double sampleRate) {
    if (pump == NULL) return;
    const float step = n60_vd_forward_step_per_frame(sampleRate);
    if (step > 0.0f) pump->forwardStep = step;
}

void N60VirtualRingPumpSetForwardGain(N60VirtualRingPump *pump, float gain) {
    if (pump == NULL) return;
    atomic_store_explicit(&pump->forwardTarget, gain < 0.0f || gain != gain ? -1.0f : (gain > 1.0f ? 1.0f : gain),
                          memory_order_relaxed);
}

float N60VirtualRingPumpForwardGain(const N60VirtualRingPump *pump) {
    return pump == NULL ? 0.0f : atomic_load_explicit((_Atomic float *)&pump->forwardApplied, memory_order_relaxed);
}

/* One callback in forward mode: ring front pair to the output buffers at the slewed gain. */
static void forwardCallback(N60VirtualRingPump *pump, AudioBufferList *out, float target) {
    const uint32_t buffers = out->mNumberBuffers;
    const AudioBuffer *first = &out->mBuffers[0];
    const uint32_t firstChannels = first->mNumberChannels;
    uint32_t frames = first->mDataByteSize / (firstChannels * (uint32_t)sizeof(float));
    for (uint32_t b = 0; b < buffers; ++b) {
        if (out->mBuffers[b].mData != NULL) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
    }
    float *base0 = (float *)first->mData;
    float *base1 = (buffers >= 2 && out->mBuffers[1].mNumberChannels == 1) ? (float *)out->mBuffers[1].mData : NULL;
    if (base0 == NULL) return;
    uint32_t done = 0;
    while (done < frames) {
        const uint32_t chunk = (frames - done) < pump->maxFrames ? (frames - done) : pump->maxFrames;
        n60_vd_ring_read(&pump->reader, pump->scratch, chunk, pump->channels);
        if (firstChannels >= 2 || base1 == NULL) {
            // Interleaved: the core writes straight into the output (a mono output gets the mean of the pair).
            n60_vd_forward_mix(&pump->forward, target, pump->forwardStep, pump->scratch, pump->channels,
                               base0 + (size_t)done * firstChannels, firstChannels, chunk);
        } else {
            n60_vd_forward_mix(&pump->forward, target, pump->forwardStep, pump->scratch, pump->channels,
                               pump->forwardScratch, 2u, chunk);
            n60_vd_split_pair(pump->forwardScratch, base0 + done, base1 + done, chunk);
        }
        done += chunk;
    }
    atomic_store_explicit(&pump->forwardApplied, pump->forward.gain, memory_order_relaxed);
}

N60_RT_NONBLOCKING_C void N60VirtualRingPumpProcess(N60VirtualRingPump *pump, uint32_t frames) {
    if (pump == NULL) return;
    while (frames > 0) {
        const uint32_t chunk = frames < pump->maxFrames ? frames : pump->maxFrames;
        n60_vd_ring_read(&pump->reader, pump->scratch, chunk, pump->channels);
        AudioBufferList list;
        list.mNumberBuffers = 1;
        list.mBuffers[0].mNumberChannels = pump->channels;
        list.mBuffers[0].mDataByteSize = chunk * pump->channels * (uint32_t)sizeof(float);
        list.mBuffers[0].mData = pump->scratch;
        // The capture proc reads only the input list; the other arguments are unused by it.
        AudioTimeStamp unused;
        memset(&unused, 0, sizeof unused);
        AudioBufferList none;
        memset(&none, 0, sizeof none);
        pump->captureProc(0, &unused, &list, &unused, &none, &unused, pump->clientData);
        frames -= chunk;
    }
}

N60_RT_NONBLOCKING_C OSStatus N60VirtualRingOutputIOProc(
    AudioDeviceID inDevice, const AudioTimeStamp * _Nonnull inNow, const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime, AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime, void * _Nullable clientData
) {
    N60VirtualRingPump *pump = (N60VirtualRingPump *)clientData;
    if (pump == NULL) return noErr;
    // E36 S8: forwarding (or still slewing down to zero) replaces the bridge: the ring goes to the DAC unprocessed.
    const float target = atomic_load_explicit(&pump->forwardTarget, memory_order_relaxed);
    if (outOutputData != NULL && outOutputData->mNumberBuffers > 0 && outOutputData->mBuffers[0].mNumberChannels > 0
        && (target >= 0.0f || pump->forward.gain > 0.0f)) {
        forwardCallback(pump, outOutputData, target > 0.0f ? target : 0.0f);
        return noErr;
    }
    if (outOutputData != NULL && outOutputData->mNumberBuffers > 0 && outOutputData->mBuffers[0].mNumberChannels > 0) {
        const AudioBuffer *first = &outOutputData->mBuffers[0];
        N60VirtualRingPumpProcess(pump, first->mDataByteSize / (first->mNumberChannels * (uint32_t)sizeof(float)));
    }
    return pump->outputProc(inDevice, inNow, inInputData, inInputTime, outOutputData, inOutputTime, pump->clientData);
}

const n60_vd_ring_reader *N60VirtualRingPumpReader(const N60VirtualRingPump *pump) {
    return &pump->reader;
}
