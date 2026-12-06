// E23 S7a (graph ABI v54): overload shed. A live switch that takes a stage out of the audio without a rebuild: the stage's
// output becomes its input delayed by exactly the stage's own latency, so the graph latency never moves. The public contract
// is "Overload shed" in n60/graph.h; the design is E23 design note S7, item 4.
//
// Realtime documentation (AGENTS.md section 4):
//  - allocation: none on the realtime thread. Each sheddable stage gets a region at the end of the snapshot arena at build:
//    a ShedState, one ring of `latency` floats per lane, a copy of the stage's state at build (the restore point) and, for the
//    denoiser, room to hold its profile across a restore. Each snapshot with an audio-modifying sheddable stage also has one
//    block of input per lane (maxBlockFrames floats each) for the stage in transition.
//  - synchronisation: the state machine is the realtime thread's (driven by mailbox records and the build flag); the control
//    thread reads only the `mirror` atomic (n60_graph_read_shed).
//  - latency: unchanged. A shed stage delays by its own latency (DENOISER: FFT size; MULTIBAND: look-ahead; CROSSTALK: 256 + its modelling delay; others 0).
//  - sample rate: any. The fade is 10 ms of frames (at least 1).
//  - channels: the stage's own lanes (a pair for IMAGE, DEESS, MULTIBAND, CROSSFEED and CROSSTALK; the lane set for DENOISER).
//  - reset: a restore copies the stage's state at build back over its state (held state, the denoiser profile, is kept).
//    The copy is bulk memory (up to about 770 KB for an 8-lane denoiser at FFT 4096), so it is spread over callbacks within
//    the graph's per-callback bulk allowance (graph.cpp rtBudgetFor: 1 KiB per frame, 4 KiB to 256 KiB, at least 4 KiB of
//    progress per callback); the stage does not run, and the delayed input stays heard, until it is done. A running stage of
//    a new snapshot whose outgoing twin was shed is reset at adopt in one copy (charged to the same allowance). Nothing else
//    resets.
#ifndef N60_CORE_SHED_HPP
#define N60_CORE_SHED_HPP

#include <atomic>
#include <cstddef>
#include <cstdint>

#include "n60/graph.h"
#include "snapshot.hpp"
#include "platform/rt.hpp"

namespace n60 {

enum ShedPhase : uint32_t {
    kShedRunning = 0,
    kShedWarm = 1,         // going down: the stage still runs and is heard while the ring fills for its latency
    kShedFade = 2,         // going down: stage output -> delayed input, linear over fadeFrames
    kShedShed = 3,         // delayed input only; the stage does not run, its state is frozen
    kShedRestoreWarm = 4,  // coming back: the reset stage runs silently for its latency; the delayed input is heard
    kShedRestoreFade = 5,  // coming back: delayed input -> stage output, linear over fadeFrames
};

struct ShedState {
    std::atomic<uint32_t> mirror;  // N60_SHED_* for n60_graph_read_shed (realtime writes, control reads)
    uint32_t phase;                // ShedPhase, realtime thread only
    uint32_t pos;                  // frames into the current warm or fade
    uint32_t ringLen;              // the stage's latency in frames (0 = no ring)
    uint32_t ringPos;              // next ring slot (shared by the lanes)
    uint32_t fadeFrames;           // 10 ms
    uint32_t passive;              // observer kinds (taps, METER_OUT): audio untouched; shed only stops them
    uint32_t laneCount;            // lanes the stage changes (0 when passive)
    uint32_t ringOff;              // arena offset: laneCount rings of ringLen floats
    uint32_t pristineOff;          // arena offset of the state copy taken at build (0 when passive)
    uint32_t stateBegin;           // arena offset of the stage's lane state (the copy covers lanes, coefficients, shared)
    uint32_t stateBytes;
    uint32_t holdOff;              // DENOISER: an n60_denoiser_state holding the profile across a restore (0 = none)
    uint32_t kind;                 // the stage kind (canonical)
    uint32_t resetLeft;            // bytes of the restore copy still to do (kShedRestoreWarm waits for 0 before the stage runs)
    uint32_t holdValid;            // the hold buffer has the denoiser profile, to be put back when the copy completes
    uint32_t ran;                  // the stage ran in the current block (shedBefore -> shedAfter)
    uint8_t lane[N60_GRAPH_MAX_CHANNELS];
};

// The public table: kinds that may be shed (the description's kind, before canonicalisation, so FINAL_METER is not).
bool shedKindSheddable(uint32_t kind) N60_RT_NONBLOCKING;

// Control thread, layout pass. Bytes of the stage's shed region (0 for a kind that is not sheddable) and of its share of the
// snapshot's input scratch (lanes x maxBlockFrames floats; 0 for observers). stateBytes: the stage's lane, coefficient and
// shared bytes as planned.
size_t shedRegionBytes(const n60_stage_desc &s, uint32_t outputChannels, size_t stateBytes);
size_t shedScratchBytes(const n60_stage_desc &s, uint32_t outputChannels, uint32_t maxBlockFrames);

// Control thread, after every stage is initialised. Lays out the region at `off`, copies the state at build, and starts the
// stage shed when the description has N60_STAGE_FLAG_SHED. False when the stage's latency disagrees with the ring planned
// from its description (a build error).
bool shedInit(SnapHeader *h, StageRec &r, uint32_t off, uint32_t descKind, uint32_t flags, uint32_t stateBegin, uint32_t stateBytes);

inline ShedState *shedOf(SnapHeader *h, const StageRec &r) { return reinterpret_cast<ShedState *>(bytes(h) + r.shedOff); }
inline const ShedState *shedOf(const SnapHeader *h, const StageRec &r) {
    return reinterpret_cast<const ShedState *>(bytes(h) + r.shedOff);
}
// Realtime thread: true when the stage runs the plain path (not sheddable, or running).
inline bool shedPlain(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    return r.shedOff == 0 || shedOf(h, r)->phase == kShedRunning;
}

// Pure. N60_PARAM_SHED record check: OK for 0 or 1 on a sheddable stage, BAD_ARGUMENT otherwise.
n60_status shedValidate(const StageRec &r, float value) N60_RT_NONBLOCKING;

// Realtime thread. Applies a shed (true) or restore (false) record.
void shedApply(SnapHeader *h, StageRec &r, bool shed) N60_RT_NONBLOCKING;

// Realtime thread, around the stage's own run while it is not running plainly. shedBefore saves the input of the stage's
// lanes and returns whether the stage must run this block; shedAfter feeds the ring and writes the heard output.
bool shedBefore(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING;
void shedAfter(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING;

// Realtime thread, at adopt (with the other small carries; `from` and `to` are at the same tick). A stage that stays shed
// takes the outgoing stage's ring, so it stays shed with no fade-in; a running stage of `to` whose outgoing twin is shed
// (frozen) returns to its state at build rather than keep the frozen state the other carries copied. Returns bytes copied.
uint64_t shedCarry(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING;

// Idle tail of a sheddable stage given its plain tail: running -> plain; shed -> its ring length; in transition -> plain +
// ring + fade.
uint32_t shedIdleTail(const SnapHeader *h, const StageRec &r, uint32_t plainTail) N60_RT_NONBLOCKING;

// Control thread. N60_SHED_* of stage `stageId`; false when there is no such sheddable stage.
bool shedRead(SnapHeader *h, uint32_t stageId, uint32_t *state);

}  // namespace n60

#endif
