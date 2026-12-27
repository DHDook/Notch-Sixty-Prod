#ifndef N60AudioUnitRackExchange_h
#define N60AudioUnitRackExchange_h

#include "N60AudioUnitLiveRackBridge.h"
#include "n60/rack_level.h"

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_AUDIO_UNIT_RACK_EXCHANGE_SLOT_COUNT 3u
#define N60_AUDIO_UNIT_RACK_EXCHANGE_NO_SLOT UINT32_MAX

typedef struct N60AudioUnitRackExchange N60AudioUnitRackExchange;
typedef struct N60AudioUnitStageFaultGate N60AudioUnitStageFaultGate;

// Per-stage fail-closed gate. Created/destroyed on the control plane. A gate
// is only returned when its atomic flag is lock-free on the current platform.
N60AudioUnitStageFaultGate * _Nullable
N60AudioUnitStageFaultGateCreate(void);

void N60AudioUnitStageFaultGateDestroy(
    N60AudioUnitStageFaultGate * _Nullable gate
);

void N60AudioUnitStageFaultGateTrip(
    N60AudioUnitStageFaultGate * _Nonnull gate
);

bool N60AudioUnitStageFaultGateIsTripped(
    const N60AudioUnitStageFaultGate * _Nonnull gate
);

// E33 S24: per-stage load reading. The render thread records the largest
// render time seen as a fraction of the buffer time and of the watchdog
// budget, both in 1/10000 units (one lock-free store, no allocation). The
// control plane takes and clears the peaks.
void N60AudioUnitStageFaultGateRecordLoad(
    N60AudioUnitStageFaultGate * _Nonnull gate,
    uint32_t bufferLoad,
    uint32_t watchdogLoad
);

void N60AudioUnitStageFaultGateTakeLoad(
    N60AudioUnitStageFaultGate * _Nonnull gate,
    uint32_t * _Nonnull bufferLoad,
    uint32_t * _Nonnull watchdogLoad
);


typedef struct {
    uint64_t publishedGeneration;
    uint64_t renderedGeneration;
    uint64_t transitionFailureCount;
    uint64_t cancelledGeneration;
    uint32_t activeSlot;
    uint32_t requestedSlot;
    uint32_t transitionFramesRemaining;
} N60AudioUnitRackExchangeStatus;

// Control-plane lifecycle. Scratch memory is allocated here, never in render.
N60AudioUnitRackExchange * _Nullable
N60AudioUnitRackExchangeCreate(
    uint32_t channelCount,
    uint32_t maximumFramesPerSlice,
    uint64_t latencyFrames,
    const N60AudioUnitLiveRackProcessor * _Nullable initialProcessor,
    uint64_t initialGeneration
);

void N60AudioUnitRackExchangeDestroy(
    N60AudioUnitRackExchange * _Nullable exchange
);

// Control-plane publication. Call FindWritableSlot first, retain the processor
// context for that slot, then publish. Publication is release/acquire ordered.
int32_t N60AudioUnitRackExchangeFindWritableSlot(
    const N60AudioUnitRackExchange * _Nonnull exchange
);

bool N60AudioUnitRackExchangePublish(
    N60AudioUnitRackExchange * _Nonnull exchange,
    uint32_t slotIndex,
    const N60AudioUnitLiveRackProcessor * _Nullable processor,
    uint64_t generation,
    uint32_t transitionFrames
);

bool N60AudioUnitRackExchangeCancelPending(
    N60AudioUnitRackExchange * _Nonnull exchange,
    uint64_t generation
);

bool N60AudioUnitRackExchangeSlotIsReclaimable(
    const N60AudioUnitRackExchange * _Nonnull exchange,
    uint32_t slotIndex
);

N60AudioUnitRackExchangeStatus N60AudioUnitRackExchangeGetStatus(
    const N60AudioUnitRackExchange * _Nonnull exchange
);

bool N60AudioUnitRackExchangeAtomicsAreLockFree(
    const N60AudioUnitRackExchange * _Nonnull exchange
);

N60AudioUnitLiveRackProcessor N60AudioUnitRackExchangeGetProcessor(
    N60AudioUnitRackExchange * _Nonnull exchange
);

// E33 G118. Attach the level tap before the processor is handed to render; the
// exchange does not own it and it must outlive the exchange. Render feeds it
// only while one generation is active; a transition or a failed stage
// interrupts a running measurement.
void N60AudioUnitRackExchangeAttachLevelTap(
    N60AudioUnitRackExchange * _Nonnull exchange,
    n60_rack_level_tap * _Nullable tap
);

// E33 G118. Match trims, attenuation only (clamped to 0...1; non-finite is 1),
// ramped in render. SetNextTrim applies to generations published from now on;
// SetActiveTrim changes the generation that is active and any that is pending.
// Control plane, same thread as Publish.
void N60AudioUnitRackExchangeSetNextTrim(
    N60AudioUnitRackExchange * _Nonnull exchange,
    float gain
);

void N60AudioUnitRackExchangeSetActiveTrim(
    N60AudioUnitRackExchange * _Nonnull exchange,
    float gain
);

// Realtime entry point. No allocation, locks, logging, dispatch, discovery,
// state serialization, or graph construction.
bool N60AudioUnitRackExchangeProcess(
    void * _Nullable context,
    const float * _Nonnull inputInterleaved,
    float * _Nonnull outputInterleaved,
    uint32_t frameCount,
    uint32_t channelCount,
    double sampleTime
);

#ifdef __cplusplus
}
#endif

#endif
