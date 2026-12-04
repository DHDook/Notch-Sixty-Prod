#ifndef N60SatelliteOutput_h
#define N60SatelliteOutput_h

// E37 S2: the Core Audio side of the satellite output path (the macOS backend; the maths is `n60/clock.h` in libn60core).
//
// Topology. The graph keeps running in the master device's output IOProc (`N60SatelliteMasterIOProc`). The graph renders
// the whole flattened physical channel set into a scratch block exactly as it does for the aggregate; the master's own
// channel range is copied to the device, and every other device's range is pushed into that satellite's resampler ring.
// Each satellite device runs its own IOProc (`N60SatelliteSlotIOProc`) that pulls from its ring through the satellite
// object (DLL, follower, resampler). Only used when `e37.clock-sync` is on and the route spans several devices.
//
// Realtime (AGENTS.md section 4). Allocation: Create, AddSatellite and Destroy only (control plane). Both IOProcs are
// allocation-free, lock-free and make no system call; the host-time conversion is arithmetic. Synchronisation: the master
// IOProc is the only pusher and the slot IOProc the only renderer of a slot; the control plane changes a slot's satellite
// only while the slot is quiesced (inactive flag set, master not inside a push, the device's IOProc stopped). Latency: the
// satellite adds `n60_satellite_latency_frames`. Sample rates: any (each device keeps its native rate). Channels: the
// master block is the flattened physical count (the bridge's limit), a satellite carries 1 to N60_CLOCK_MAX_CHANNELS.
// Reset: `N60SatelliteTeeActivate` relocks (silent restart, fade-in on lock).
//
// E37 S4a: an optional offset probe (`n60_clock_probe`) runs over the flattened block after the graph renders it and
// before the master scatter and the satellite pushes, so a probe on a satellite channel goes through its ring and
// resampler as music does. Attach and detach use the same busy/active handshake as a slot: the pointer is atomic, the
// master marks itself busy before it loads it, and detach waits (bounded) for the master to leave before the caller frees
// the probe. Activating a slot and stopping clear the probe (a restarting satellite invalidates a measurement).

#include <CoreAudio/CoreAudio.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

#include "n60/clock.h"
#include "../Realtime/N60LiveNChannelBridge.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_SATELLITE_MAX_SLOTS 8u

typedef struct N60SatelliteSlot {
    n60_satellite * _Nullable satellite;   // set by the control plane while the slot is quiesced
    uint32_t firstChannel;                 // first flattened physical channel this satellite carries
    uint32_t channelCount;
    uint32_t maxFrames;
    float * _Nullable pushScratch;        // channelCount x maxFrames, master thread
    float * _Nullable renderScratch;       // channelCount x maxFrames, satellite thread
    _Atomic uint32_t active;               // 1: the master pushes and the device is running
    _Atomic uint64_t callbacks;
    _Atomic uint64_t oversizedBlocks;      // blocks larger than the scratch (output silent)
} N60SatelliteSlot;

typedef struct N60SatelliteTee {
    N60LiveNChannelBridge * _Nonnull bridge;
    uint32_t physicalChannelCount;         // the bridge's flattened width (all devices)
    uint32_t masterFirst;                  // the master device's range inside it
    uint32_t masterCount;
    uint32_t maxFrames;
    float * _Nullable scratch;             // physicalChannelCount x maxFrames
    uint32_t slotCount;
    N60SatelliteSlot slots[N60_SATELLITE_MAX_SLOTS];
    _Atomic uint32_t masterBusy;           // 1 while the master IOProc may touch a slot's satellite or the probe
    _Atomic(n60_clock_probe * _Nullable) probe; // E37 S4a: the offset probe (control plane attaches and detaches)
    _Atomic uint64_t masterCallbacks;
    _Atomic uint64_t oversizedBlocks;
} N60SatelliteTee;

// Control plane.
N60SatelliteTee * _Nullable N60SatelliteTeeCreate(
    N60LiveNChannelBridge * _Nonnull bridge, uint32_t physicalChannelCount, uint32_t masterFirst, uint32_t masterCount,
    uint32_t maxFrames);
void N60SatelliteTeeDestroy(N60SatelliteTee * _Nullable tee);
// Adds a slot (inactive, no satellite yet); returns its index, or -1 on a bad range, a full table or failed allocation.
int32_t N60SatelliteTeeAddSlot(N60SatelliteTee * _Nonnull tee, uint32_t firstChannel, uint32_t channelCount);
// The slot's address (stable for the tee's lifetime; Swift cannot index the fixed C array). Null when out of range.
N60SatelliteSlot * _Nullable N60SatelliteTeeSlot(N60SatelliteTee * _Nonnull tee, uint32_t slot);
// Oversized blocks seen (the block was larger than the scratch; its output was silence). Any thread.
uint64_t N60SatelliteTeeOversizedBlocks(const N60SatelliteTee * _Nonnull tee);
uint64_t N60SatelliteSlotOversizedBlocks(const N60SatelliteSlot * _Nonnull slot);
// Marks the slot inactive and waits (bounded) until the master IOProc is not inside a push. The caller stops the device's
// IOProc itself. Returns false when the master did not leave within the bound (the slot stays inactive).
bool N60SatelliteTeeQuiesce(N60SatelliteTee * _Nonnull tee, uint32_t slot);
// Only on a quiesced slot. Returns the previous satellite WITHOUT destroying it: a device that vanished may still have a
// callback in flight, so the caller keeps it until every IOProc is destroyed, then calls n60_satellite_destroy.
// The satellite pointer is shared by three threads; it is safe only through the active flag (release/acquire) and the quiesce order.
n60_satellite * _Nullable N60SatelliteTeeSetSatellite(N60SatelliteTee * _Nonnull tee, uint32_t slot, n60_satellite * _Nullable satellite);
// Relocks the satellite and lets the master push into it again. Call before starting the device's IOProc.
void N60SatelliteTeeActivate(N60SatelliteTee * _Nonnull tee, uint32_t slot);

// E37 S4a. Attaches the probe (null detaches). Returns false when the master did not leave its block within the bound; the
// old probe must then not be freed. Control plane.
bool N60SatelliteTeeSetProbe(N60SatelliteTee * _Nonnull tee, n60_clock_probe * _Nullable probe);

// The master device's output IOProc (clientData: the tee) and a satellite device's output IOProc (clientData: the slot).
OSStatus N60SatelliteMasterIOProc(
    AudioDeviceID inDevice, const AudioTimeStamp * _Nonnull inNow, const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime, AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime, void * _Nullable inClientData);
OSStatus N60SatelliteSlotIOProc(
    AudioDeviceID inDevice, const AudioTimeStamp * _Nonnull inNow, const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime, AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime, void * _Nullable inClientData);

#ifdef __cplusplus
}
#endif

#endif
