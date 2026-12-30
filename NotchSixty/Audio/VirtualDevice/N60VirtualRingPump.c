// E36 S3: see N60VirtualRingPump.h.
//
// Realtime documentation (AGENTS.md section 4):
//   Allocation: none in Process or the IOProc; the scratch is allocated in Create.
//   Synchronisation: none. The reader is owned by the DAC callback; the control plane reads counters relaxed.
//   Latency: the ring's prime level (default 1024 frames) plus whatever the bridge's startup gate adds.
//   Rates: any; the pump moves frames. Channels: the ring may carry 1 to 16; the pump reads `channels` of them (2 for the stereo bridge, the program layout's count for
//   the N-channel and binaural bridges), through the capture proc the session passes in.
//   Scratch is maxFrames*channels floats (the DAC buffer size); larger callbacks are chunked, so 384 kHz needs no more.
//   captureProc and outputProc are the bridges' own nonblocking IOProcs (contract, not checked by the compiler). For a
//   DAC group (E36 S12) outputProc is N60SatelliteMasterIOProc with its own client pointer (the tee): the other DACs only
//   ever receive what the bridge rendered. The oversize forward branch below does not call it, so they underrun to silence.
//   Processing-off forward (E36 S8, S8b): the control plane stores a target gain (negative: off) with a relaxed atomic
//   store; the DAC callback keeps running the bridge (capture and output, so its FIFO, graph state and meters stay current
//   under the processing-off hold, G31 and G32), then overwrites the output buffers with the ring, unprocessed, through
//   n60_vd_forward_mix_routed (core) on the session's forward routes (its output channel map, G30). It leaves forward mode
//   only after the gain has slewed to zero, so Start (the bridge fading in) and a volume change never click. The routes are
//   a fixed array set before IO starts. A callback larger than `maxFrames` (never expected: the session passes the DAC
//   buffer size) forwards chunk by chunk without the bridge for that callback.
//   Rate check: a ring whose header rate is not the DAC's (a player moved the driver and the DAC has not followed yet) is
//   read as silence, never played at the wrong speed. The callback loads the header's rate and write position atomically,
//   and holds the reader at the live edge and not running, so it re-primes when the rates agree and the control plane sees
//   no running reads to steer on. `ringRate` is set before IO starts.
//   Reset: the reader re-primes on attach, epoch change, underrun and after a rate mismatch; Destroy frees the scratch.
#include "N60VirtualRingPump.h"

#include "n60/vd_forward.h"

#include <errno.h>
#include <stdatomic.h>
#include <stddef.h>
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
    void *clientData;             /* the capture proc's */
    void *outputClientData;       /* the output proc's; equals clientData unless configured; set before IO starts */
    AudioDeviceIOProc captureProc;
    AudioDeviceIOProc outputProc;
    n60_vd_ring_reader reader;
    float *scratch;
    uint32_t maxFrames;
    uint32_t channels;
    uint32_t ringRate;            /* the DAC's rate in Hz, 0 until configured; set before IO starts */
    _Atomic float forwardTarget;  /* < 0: not forwarding */
    n60_vd_forward forward;       /* DAC callback only */
    _Atomic float forwardApplied; /* mirror of forward.gain for the control thread */
    float forwardStep;
    _Atomic uint32_t forwardRouteCount; /* set before IO starts; 0 while a (late) configure copies the table */
    n60_vd_forward_route forwardRoutes[N60_VD_FORWARD_MAX_ROUTES];
};

_Static_assert(sizeof(N60OutputBuffer) == sizeof(AudioBuffer), "N60OutputBuffer mirrors AudioBuffer");
_Static_assert(offsetof(N60OutputBuffer, channels) == offsetof(AudioBuffer, mNumberChannels), "channels");
_Static_assert(offsetof(N60OutputBuffer, byteSize) == offsetof(AudioBuffer, mDataByteSize), "byte size");
_Static_assert(offsetof(N60OutputBuffer, data) == offsetof(AudioBuffer, mData), "data");

N60VirtualRingPump *N60VirtualRingPumpCreateWithProcs(
    void *clientData, AudioDeviceIOProc captureProc, AudioDeviceIOProc outputProc, uint32_t channels,
    const void *ringBase, size_t ringBytes, uint32_t primeFrames, uint32_t maxFrames
) {
    if (clientData == NULL || captureProc == NULL || outputProc == NULL || ringBase == NULL || maxFrames == 0
        || channels == 0 || channels > N60_VD_RING_MAX_CHANNELS) return NULL;
    N60VirtualRingPump *pump = (N60VirtualRingPump *)calloc(1, sizeof *pump);
    if (pump == NULL) return NULL;
    pump->scratch = (float *)calloc((size_t)maxFrames * channels, sizeof(float));
    if (pump->scratch == NULL || n60_vd_ring_reader_attach(&pump->reader, ringBase, ringBytes, primeFrames) != N60_VD_OK) {
        free(pump->scratch);
        free(pump);
        return NULL;
    }
    atomic_init(&pump->forwardTarget, -1.0f);
    atomic_init(&pump->forwardApplied, 0.0f);
    n60_vd_forward_init(&pump->forward);
    pump->forwardStep = n60_vd_forward_step_per_frame(48000.0);
    atomic_init(&pump->forwardRouteCount,
                n60_vd_forward_routes_speaker(NULL, 2u, pump->forwardRoutes, N60_VD_FORWARD_MAX_ROUTES));
    pump->clientData = clientData;
    pump->outputClientData = clientData;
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
    free(pump);
}

void N60VirtualRingPumpConfigureOutputClientData(N60VirtualRingPump *pump, void *clientData) {
    if (pump != NULL && clientData != NULL) pump->outputClientData = clientData;
}

void N60VirtualRingPumpConfigureForward(N60VirtualRingPump *pump, double sampleRate) {
    if (pump == NULL) return;
    const float step = n60_vd_forward_step_per_frame(sampleRate);
    if (step > 0.0f) {  // a finite, positive rate
        pump->forwardStep = step;
        pump->ringRate = (uint32_t)(sampleRate + 0.5);
    }
}

void N60VirtualRingPumpSetForwardGain(N60VirtualRingPump *pump, float gain) {
    if (pump == NULL) return;
    atomic_store_explicit(&pump->forwardTarget, gain < 0.0f || gain != gain ? -1.0f : (gain > 1.0f ? 1.0f : gain),
                          memory_order_relaxed);
}

float N60VirtualRingPumpForwardGain(const N60VirtualRingPump *pump) {
    return pump == NULL ? 0.0f : atomic_load_explicit((_Atomic float *)&pump->forwardApplied, memory_order_relaxed);
}

void N60VirtualRingPumpConfigureForwardRoutes(N60VirtualRingPump *pump, const n60_vd_forward_route *routes, uint32_t count) {
    if (pump == NULL) return;
    if (routes == NULL) count = 0;
    if (count > N60_VD_FORWARD_MAX_ROUTES) count = N60_VD_FORWARD_MAX_ROUTES;
    // Contract: before IO starts. A late call still never hands the callback a half-copied table under a stale count:
    // the count drops to zero first (silent forward for that block) and is published with release after the copy.
    atomic_store_explicit(&pump->forwardRouteCount, 0u, memory_order_release);
    if (count > 0) memcpy(pump->forwardRoutes, routes, (size_t)count * sizeof *routes);
    atomic_store_explicit(&pump->forwardRouteCount, count, memory_order_release);
}

uint32_t N60VirtualRingPumpForwardRouteCount(const N60VirtualRingPump *pump) {
    return pump == NULL ? 0u : atomic_load_explicit((_Atomic uint32_t *)&pump->forwardRouteCount, memory_order_acquire);
}

/* Fills `frames` of the scratch from the ring, or with silence while the ring runs at another rate than the DAC. */
static void readRing(N60VirtualRingPump *pump, uint32_t frames) {
    const n60_vd_ring_header *header = (const n60_vd_ring_header *)pump->reader.base;
    const uint32_t rate = atomic_load_explicit((const _Atomic uint32_t *)&header->sampleRate, memory_order_relaxed);
    if (pump->ringRate == 0u || rate == pump->ringRate) {
        n60_vd_ring_read(&pump->reader, pump->scratch, frames, pump->channels);
        return;
    }
    pump->reader.running = 0u;
    pump->reader.readPos = atomic_load_explicit((const _Atomic uint64_t *)&header->writeFrames, memory_order_acquire);
    atomic_store_explicit((_Atomic uint32_t *)&pump->reader.fillFrames, 0u, memory_order_relaxed);
    memset(pump->scratch, 0, (size_t)frames * pump->channels * sizeof(float));
}

/* One callback in forward mode. The bridge runs first on the real buffers (its output is under the processing-off hold and
 * is overwritten), then the ring block it was fed is routed to the output at the slewed gain. */
static void forwardCallback(
    N60VirtualRingPump *pump, AudioDeviceID inDevice, const AudioTimeStamp *inNow, const AudioBufferList *inInputData,
    const AudioTimeStamp *inInputTime, AudioBufferList *out, const AudioTimeStamp *inOutputTime, float target
) {
    const AudioBuffer *first = &out->mBuffers[0];
    const uint32_t frames = first->mDataByteSize / (first->mNumberChannels * (uint32_t)sizeof(float));
    const N60OutputBuffer *buffers = (const N60OutputBuffer *)(const void *)out->mBuffers;
    const uint32_t routeCount = atomic_load_explicit(&pump->forwardRouteCount, memory_order_acquire);
    if (frames <= pump->maxFrames) {
        // One chunk: the scratch still holds the block the capture proc was given.
        N60VirtualRingPumpProcess(pump, frames);
        pump->outputProc(inDevice, inNow, inInputData, inInputTime, out, inOutputTime, pump->outputClientData);
        n60_vd_forward_mix_routed(&pump->forward, target, pump->forwardStep, pump->scratch, pump->channels,
                                  pump->forwardRoutes, routeCount, buffers, out->mNumberBuffers, 0u, frames);
    } else {
        uint32_t done = 0;
        while (done < frames) {
            const uint32_t chunk = (frames - done) < pump->maxFrames ? (frames - done) : pump->maxFrames;
            readRing(pump, chunk);
            n60_vd_forward_mix_routed(&pump->forward, target, pump->forwardStep, pump->scratch, pump->channels,
                                      pump->forwardRoutes, routeCount, buffers, out->mNumberBuffers, done, chunk);
            done += chunk;
        }
    }
    atomic_store_explicit(&pump->forwardApplied, pump->forward.gain, memory_order_relaxed);
}

N60_RT_NONBLOCKING_C void N60VirtualRingPumpProcess(N60VirtualRingPump *pump, uint32_t frames) {
    if (pump == NULL) return;
    while (frames > 0) {
        const uint32_t chunk = frames < pump->maxFrames ? frames : pump->maxFrames;
        readRing(pump, chunk);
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
    // E36 S8/S8b: forwarding (or still slewing down to zero): the bridge runs, then the ring overwrites the output unprocessed.
    const float target = atomic_load_explicit(&pump->forwardTarget, memory_order_relaxed);
    if (outOutputData != NULL && outOutputData->mNumberBuffers > 0 && outOutputData->mBuffers[0].mNumberChannels > 0
        && (target >= 0.0f || pump->forward.gain > 0.0f)) {
        forwardCallback(pump, inDevice, inNow, inInputData, inInputTime, outOutputData, inOutputTime,
                        target > 0.0f ? target : 0.0f);
        return noErr;
    }
    if (outOutputData != NULL && outOutputData->mNumberBuffers > 0 && outOutputData->mBuffers[0].mNumberChannels > 0) {
        const AudioBuffer *first = &outOutputData->mBuffers[0];
        N60VirtualRingPumpProcess(pump, first->mDataByteSize / (first->mNumberChannels * (uint32_t)sizeof(float)));
    }
    return pump->outputProc(inDevice, inNow, inInputData, inInputTime, outOutputData, inOutputTime, pump->outputClientData);
}

const n60_vd_ring_reader *N60VirtualRingPumpReader(const N60VirtualRingPump *pump) {
    return &pump->reader;
}
