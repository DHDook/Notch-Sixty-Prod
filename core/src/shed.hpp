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
//    progress per callback); the stage does not run, and the delayed input stays heard, until it is done. A shed again before
//    the copy is done puts the held profile back at once, so a frozen stage always holds its learned profile; the hold stays
//    valid until the next shed block, so a flood of shed/restore records costs at most one profile export and one import
//    per stage per callback.
//  - republish (G68): a stage of the new snapshot takes its outgoing twin's shed state (phase, fade position, ring) and then
//    its build flag as if it were a record. So a twin that was shed and is published without the flag restores through the
//    same spread copy (never one large copy at adopt), a twin caught mid-restore restarts its copy from the start (the other
//    carries leave it half reset), and a running twin published with the flag sheds through the warm and fade (no silence).
//    The target (build flag, then each record) is kept in ShedState::target, so a second carry of the same snapshot (the
//    deferred fade-less swap) applies it again rather than reading it from a phase the first carry changed.
//    Bulk copies at adopt: each denoiser caught mid-restore puts its held profile back (about 24 KiB), charged at adopt.
//    The ring of each stage whose twin is heard through it (fading, shed or restoring: lanes x latency floats, 128 KiB for
//    8 denoiser lanes at FFT 4096 or a 2-lane multiband at the 16384-frame maximum look-ahead) is not copied at adopt (G121):
//    shedCarry only plans it (ringSrcOff, ringCarryLeft) and shedRingStep copies it over the next callbacks within the
//    bulk allowance, in lockstep with the outgoing snapshot, which the graph keeps live until the copy is done (a fade-less
//    publish that cannot finish it at adopt becomes a deferred swap; a publish during that waits as for any rebuild, so a
//    republish mid-carry carries from the finished snapshot). A ring slot is the same at the same ring position in both
//    instances (equal input, equal position), so copying late is exact; the incoming stage's own writes meanwhile agree
//    with it when the input is the same. A warming twin's ring is never copied. The deferred swap plans the copy again (a stage
//    downstream of a lazily carried FIR wrote its ring from the not-yet-warm output); a deferral for the ring copy alone does
//    not plan it again (it would overwrite what the incoming wrote since the adopt).
//    G123: the copy skips every slot the incoming stage has written since the plan (ringPlanPos, ringWrote: delayAll counts
//    them while a copy is pending). Those slots hold the incoming snapshot's own input, which is what its twin will hear;
//    copying the outgoing one over them would splice the two when a post to the outgoing epoch or a publish that changes a
//    stage upstream lands during the copy. The slots not yet written still hold the shared history from before the adopt,
//    so the heard delayed input is exact whatever happens upstream. Limit: the second carry of a deferral that waited for a lazy
//    FIR plans the rings again (the FIR was not warm), so an upstream change in that same publish can still splice at most the
//    stage's latency; a stage heard only since the first carry (a record posted meanwhile) is planned at the second carry.
//    Copy bound: shedRingStep copies at most the allowance it is given, except that the render step gives it at least
//    kShedMinChunk (4 KiB) so the copy always progresses (as the restore copy does): a callback whose allowance another
//    carry spent may copy up to 4 KiB over it. This is the accepted design (a stage never waits forever behind a spent
//    allowance); n60_graph_debug_peak_ring_copy_bytes reports the uncapped per-callback ring copy so a test pins it.
//    Silence bound: a ring carries only when the stage's latency and lanes are unchanged; otherwise (and for a stage new in
//    the publish that is built shed) the delayed input is silent for at most the new latency, which is a latency change the
//    host publishes with a rebuild fade anyway.
#ifndef N60_CORE_SHED_HPP
#define N60_CORE_SHED_HPP

#include <atomic>
#include <cstddef>
#include <cstdint>

#include "n60/graph.h"
#include "snapshot.hpp"
#include "platform/rt.hpp"

namespace n60 {

constexpr uint64_t kShedMinChunk = 4096;  // bytes of restore or ring copy per callback even when the allowance is spent (progress)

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
    uint32_t target;               // 1: shed is the target (the build flag, then the last record); read by a republish
    uint32_t ringSrcOff;           // republish (G121): arena offset of the outgoing twin's ring, in the outgoing snapshot
    uint32_t ringCarryLeft;        // bytes of the twin's ring still to copy (spread over callbacks by shedRingStep)
    uint32_t ringPlanPos;          // G123: ringPos when the copy was planned
    uint32_t ringWrote;            // G123: frames this ring has written since the plan (saturates at ringLen); those slots are not copied
    uint8_t lane[N60_GRAPH_MAX_CHANNELS];
};
static_assert(std::atomic<uint32_t>::is_always_lock_free, "the shed mirror is read by the control thread without locks");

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

// Realtime thread, at adopt, before the denoiser carry: a denoiser caught mid-restore has had part of its learned profile
// overwritten by the copy; put the held profile back into its live state so the carry and the park read it (the copy goes on
// and puts the profile back again when it finishes). Charged to the bulk allowance.
void shedSettleHeld(SnapHeader *h) N60_RT_NONBLOCKING;

// Realtime thread, at adopt (with the other small carries; `from` and `to` are at the same tick). Each audio stage of `to`
// with a twin in `from` (same id and kind) takes the twin's shed phase, fade position and (when the latency and lanes match)
// ring, then its own build flag is applied as a shed or restore record would be (see "republish" above). Returns the ring
// bytes copied; the profile export of a restore that starts here is charged directly.
// planRings false (the deferred swap's second carry when no lazily carried FIR was waiting, G123) leaves the ring plan and the
// slots the incoming wrote since the adopt alone.
uint64_t shedCarry(SnapHeader *from, SnapHeader *to, bool planRings = true) N60_RT_NONBLOCKING;

// Realtime thread (G121): copies up to `allowance` bytes of the rings shedCarry planned from `from` into `to`, stage by stage.
// Returns the bytes copied; *pending is true while any ring bytes are still to copy. Not charged: the caller charges it.
uint64_t shedRingStep(SnapHeader *from, SnapHeader *to, uint64_t allowance, bool *pending) N60_RT_NONBLOCKING;

// Idle tail of a sheddable stage given its plain tail: running -> plain; shed -> its ring length; in transition -> plain +
// ring + fade.
uint32_t shedIdleTail(const SnapHeader *h, const StageRec &r, uint32_t plainTail) N60_RT_NONBLOCKING;

// Control thread. N60_SHED_* of stage `stageId`; false when there is no such sheddable stage.
bool shedRead(SnapHeader *h, uint32_t stageId, uint32_t *state);

}  // namespace n60

#endif
