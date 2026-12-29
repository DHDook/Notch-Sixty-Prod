// libn60core graph host and C ABI (E6 S2 skeleton, S3 snapshot swap). Portable C++20:
// standard library only, no Apple framework. Compiled without exceptions or RTTI.
//
// Realtime documentation (docs/REALTIME_RULES.md), for n60_graph_process:
//  - allocation: none. Snapshots are built on the control thread; the callback only
//    exchanges a pointer, drains a fixed ring and runs stages over preallocated state.
//  - synchronisation: lock-free only. One atomic exchange adopts a snapshot (acquire);
//    the mailbox and retire queue are single-producer single-consumer rings.
//    Retiring never frees on the realtime thread.
//  - topology rebuild (S6): the incoming snapshot runs in parallel with the live one on scratch buffers
//    allocated at build, warms up silently, then an equal-power crossfade replaces the live one. Both
//    graphs run for the duration, so the block cost is the sum of both; an optional CPU budget refuses a
//    rebuild whose measured warm-up cost is too high. The timing call (steady_clock) is the only
//    system interaction on the callback and only happens while a budget is set and a rebuild is warming.
//  - latency: reported by n60_graph_latency_frames (per lane, the sum of each stage's frames from one rule, stageAddedLatency;
//    n60_graph_describe_latency reports the same per stage, ABI v57).
//  - sample rate: fixed at build, any rate in [8 kHz, 768 kHz]; no resampling.
//  - channels: 1..N60_GRAPH_MAX_CHANNELS in and out, fixed at build.
//  - reset: a topology change is a new snapshot with fresh state, warmed up before it is heard; there is
//    no in-place reset, and parameters never reset state. One exception, the denoiser noise profile (ABI v9):
//    it is the only state that takes seconds of program audio to learn or is captured by the user, so the
//    adopting realtime block copies it from the live stage into the new one (a bounded copy of at most three
//    arrays of 2049 floats and a few counters), parks it in a preallocated slot while no stage exists, and
//    restores it when a stage of the same FFT size returns. The stream state (input, overlap-add, gain
//    history) is not copied: the new stage's warm-up covers it. The second exception, ABI v10 (E6 S8d): a FIR
//    stage that is the same filter in the new snapshot (id, taps, lanes) has its running state copied at adoption
//    (one bounded memcpy per lane), so an unrelated topology change never restarts a convolver; a new or changed
//    one warms for its whole tap length before the crossfade.
//  - late blocks (ABI v54, E23 S7a): the load window's existing clock pair also decides whether the block was late (render
//    time over the deadline fraction of its period); one relaxed single-writer counter store, no extra clock read. Blocks
//    rendered during a rebuild are counted apart. The overload shed itself is shed.hpp (a stage-level state switch driven by
//    mailbox records; nothing rebuilds and the latency never moves).
#include <algorithm>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstring>
#include <new>

#include "n60/graph.h"
#include "snapshot.hpp"
#include "idle.hpp"
#include "shed.hpp"
#include "stages_cleanup.hpp"
#include "stages_image.hpp"
#include "stages_loudness.hpp"
#include "stages_multiband.hpp"
#include "stages_restore.hpp"
#include "stages_mimo.hpp"
#include "stages_dsp.hpp"
#include "stages_system.hpp"
#include "upmix/stage.hpp"
#include "platform/fpenv.hpp"
#include "platform/rt.hpp"
#include "platform/rt_clock.hpp"

namespace {

constexpr uint32_t kRetireSlots = 16;
constexpr uint32_t kMailboxSlots = 1024;  // power of two
constexpr uint32_t kDrainCap = 256;       // mailbox records applied per block
constexpr uint32_t kJoinCap = 4 * N60_PEQ_MAX_SECTIONS;  // the most one PEQ stage's run may pass it by
// Bulk clear / copy per callback (E9 S2, design note 5; scaled with the block length in S2b so the memset/memcpy share
// of a callback is the same at 32 frames at 384 kHz as at 256 frames at 48 kHz): 1 KiB per frame, between 4 KiB and
// 256 KiB. A block of 256 frames or more gets the full 256 KiB.
constexpr uint64_t kRtBudgetMax = 256 * 1024;
constexpr uint64_t kRtBudgetMin = 4 * 1024;
constexpr uint64_t kRtBudgetPerFrame = 1024;
constexpr uint64_t rtBudgetFor(uint32_t frames) {
    const uint64_t b = static_cast<uint64_t>(frames) * kRtBudgetPerFrame;
    return b < kRtBudgetMin ? kRtBudgetMin : (b > kRtBudgetMax ? kRtBudgetMax : b);
}

struct MailboxRecord {
    uint32_t stageId;
    uint32_t paramIndex;
    float value;
    uint32_t epoch;
    uint32_t joinsNext;  // 1 = the next record is of the same batch and PEQ stage
};

}  // namespace

struct n60_graph {
    // Fixed for the life of the handle.
    double sampleRate;
    uint32_t maxBlockFrames;
    uint32_t inputChannels;
    uint32_t outputChannels;

    // Hand-off. pending: control -> realtime. retire ring: realtime -> control.
    std::atomic<n60::SnapHeader *> pending{nullptr};
    n60::SnapHeader *retireSlots[kRetireSlots] = {};
    std::atomic<uint32_t> retireHead{0};  // control consumes
    std::atomic<uint32_t> retireTail{0};  // realtime produces

    MailboxRecord mailbox[kMailboxSlots];
    std::atomic<uint32_t> mailHead{0};  // realtime consumes
    std::atomic<uint32_t> mailTail{0};  // control produces

    n60::SnapHeader *current = nullptr;   // realtime thread only
    n60::SnapHeader *incoming = nullptr;  // realtime thread only; the snapshot being faded in
    n60::SnapHeader *latest = nullptr;    // control thread only; newest published, not owned
    uint32_t nextEpoch = 2;               // control thread only

    // Rebuild options. Control writes; fadeFrames is stamped into each snapshot at publish.
    uint32_t fadeFrames = 0;
    // Fade law of the later publishes (n60_rebuild_options.reserved): 0 equal-power, 1 linear (E27 S3b), 2 linear only where
    // both graphs delay every lane alike (E38 S27 part 4).
    uint32_t fadeLaw = 0;
    // E38 S27 part 4 (G164), control thread only: the newest epoch published with law 0, and with law 2 (0 = none). Each
    // snapshot is stamped with both, so a rebuild that skips over an edit nobody heard still fades by that edit's law.
    uint32_t unlikeEpoch = 0;
    uint32_t delayCheckEpoch = 0;
    std::atomic<uint32_t> cpuBudgetBits{0};  // float percent; 0 = no budget (realtime reads)

    // Rebuild state, realtime thread only.
    uint32_t phase = 0;  // 0 idle, 1 warming, 2 fading
    uint32_t warmLeft = 0;
    uint32_t fadePos = 0;
    uint64_t rebuildPlayed = 0;   // frames rendered since the rebuild began
    uint32_t readingsApart = 0;   // the largest latency difference between the two graphs at a stage that keeps readings
    uint32_t readingsLeft = 0;  // frames for which the last rebuild's readings still settle (snapshot.hpp, settleReadings)
    bool fadeLinear = false;  // law of the rebuild in progress, decided at adoption
    uint32_t ancStages = 0;
    uint32_t mimoStages = 0;  // MIMO treatment stages muted by the rebuild in progress
    double warmSeconds = 0.0;  // audio time covered by the warm-up so far
    double warmCost = 0.0;     // processing time spent on it
    float *scratch = nullptr;  // outputChannels * maxBlockFrames, incoming render target
    float *scratchLane[N60_GRAPH_MAX_CHANNELS] = {};

    // E20 S5. Parallel render jobs and the per-thread FFT scratch (jobs.hpp). Workers are the host's threads.
    n60::JobHost jobs;

    std::atomic<uint32_t> rbState{0};
    std::atomic<uint32_t> rbLast{0};
    std::atomic<uint32_t> rbAnc{0};
    std::atomic<uint32_t> rbCpuBits{0};
    std::atomic<uint64_t> rbCompleted{0};
    std::atomic<uint64_t> rbRefused{0};
    std::atomic<uint64_t> rbCancelled{0};

    // A rebuild that is refused or cancelled retires its incoming snapshot. failedEpoch (newest such epoch,
    // written by the realtime thread) lets control re-point `latest` at the live snapshot before it frees it,
    // and lets the mailbox drop records aimed at a dead epoch instead of stalling behind them.
    std::atomic<uint32_t> failedEpoch{0};
    std::atomic<n60::SnapHeader *> liveSnap{nullptr};  // current, for control to fall back on (freed only by collect)

    std::atomic<uint32_t> liveEpoch{0};
    std::atomic<uint32_t> publishedEpoch{0};
    std::atomic<uint32_t> latency{0};
    std::atomic<uint64_t> paramsApplied{0};
    std::atomic<uint64_t> paramsDropped{0};
    std::atomic<uint64_t> sanitised{0};
    std::atomic<uint64_t> snapshotsRetired{0};

    // ABI v9. Realtime thread only: the denoiser profile kept while the live snapshot has no DENOISER stage
    // (fftSize 0 = none). Part of the handle, so nothing is allocated when it is used.
    n60_denoiser_state parked{};

    // E9 S2. Bulk clearing and copying left in the current callback (bytes); the snapshots point at it. Realtime
    // thread only. `budgetPeak` is the most any callback has used, for the tests (graph_debug.hpp).
    uint64_t rtBudget = 0;
    uint64_t rtBudgetStart = 0;  // this callback's allowance, for the peak
    std::atomic<uint64_t> budgetPeak{0};
    uint64_t ringCopyNow = 0;  // G123: shed-ring bytes copied in this callback (uncapped by the allowance), realtime thread only
    std::atomic<uint64_t> ringCopyPeak{0};  // the most any callback has copied, for the tests (graph_debug.hpp)
    // E20 S2. Render load window. The accumulators belong to the realtime thread; the published values are atomics
    // the control thread reads (bits of a float, and the block count that makes them valid).
    double loadBusy = 0.0;      // seconds spent rendering in the open window
    double loadPeriod = 0.0;    // seconds of audio in the open window
    double loadPeak = 0.0;      // worst block in the open window
    uint32_t loadBlocks = 0;
    std::atomic<uint32_t> loadMeanBits{0};
    std::atomic<uint32_t> loadPeakBits{0};
    std::atomic<uint32_t> loadWindowBlocks{0};
    std::atomic<uint32_t> carryAbandoned{0};  // lazy carries given up for an upstream parameter post (S2b)
    bool carryActive = false;  // a lazy FIR carry from current to incoming still has bytes to copy
    bool shedCarryActive = false;  // G121: shed rings of the outgoing snapshot still to copy into the incoming one
    bool firDeferred = false;  // G123: the deferred swap waits for a lazy FIR carry (its second carry plans the shed rings again)
    bool reCarried = false;  // the deferred swap has carried the small state a second time
    uint64_t smallCarryBytes = 0;  // bytes the small stage-state carries copy (G38), for the deferred swap's re-carry
    n60::FirCarryCursor carry;

    // ABI v13: the EXTERNAL stage's host callback and its rebuild-fade scratch.
    n60::ExternalSlot external;

    // ABI v53 (E23 S5a): idle render path. The policy is the control thread's switch (default off). Everything below it
    // is realtime-thread state; the atomics mirror it for n60_graph_get_idle_status.
    std::atomic<uint32_t> idlePolicy{0};
    bool idleArmed = false;              // the policy as the realtime thread last saw it
    bool idleOn = false;                 // the last block was skipped
    uint32_t idleSilentFrames = 0;       // continuous silent input, saturating
    uint32_t idleLastBlockers = 0;
    n60::SnapHeader *idleSeen = nullptr; // snapshot the tails were computed for
    std::atomic<uint32_t> idleOnMirror{0};
    std::atomic<uint32_t> idleBlockersMirror{0};
    std::atomic<uint32_t> idleTailMirror{0};
    std::atomic<uint32_t> idleHoldMirror{0};
    std::atomic<uint32_t> idleSilentMirror{0};
    std::atomic<uint64_t> idleRenders{0};  // E23 S5f: settling stages rendered in full while idle (graph_debug.hpp)
    std::atomic<uint64_t> idleEntries{0};
    std::atomic<uint64_t> idleBlocks{0};
    std::atomic<uint64_t> idleRefused{0};

    // ABI v54 (E23 S7a): late blocks. The fraction is the control thread's (float bits); the counts are the realtime thread's
    // (single writer: load and store, no read-modify-write).
    std::atomic<uint32_t> deadlineBits{0x3f666666u};  // N60_GRAPH_DEADLINE_FRACTION_DEFAULT (0.9f)
    std::atomic<uint64_t> lateBlocks{0};
    std::atomic<uint64_t> lateBlocksInRebuild{0};
#ifdef N60_GRAPH_PROFILE
    std::atomic<uint64_t> debugCostBits{0};  // test hook: a render-cost ratio (double bits) the load window reports instead of the clock
    void (*debugRetired)(void *, uint32_t) N60_RT_NONBLOCKING = nullptr;  // test hook: called as soon as a graph can be collected
    void *debugRetiredContext = nullptr;
#endif
};

namespace {

uint32_t retireOccupancy(const n60_graph *g) {
    return g->retireTail.load(std::memory_order_acquire) - g->retireHead.load(std::memory_order_relaxed);
}

// Control thread: if the newest published snapshot was refused or cancelled, fall back to the live one.
void syncLatest(n60_graph *g) {
    if (g->latest->epoch == g->failedEpoch.load(std::memory_order_acquire)) {
        n60::SnapHeader *live = g->liveSnap.load(std::memory_order_acquire);
        if (live != nullptr) g->latest = live;
    }
}

// Realtime thread. Hands `snap` to the control thread, which may free it at once: the last thing done with it, and only when no
// reader can find it any more. So a new live graph is in `liveSnap` before the old one comes here; the release of `retireTail`
// makes that visible to whoever collects it. A reader that loaded the old `liveSnap` before is safe: reads and n60_graph_collect
// are control calls, one at a time (one control thread, or one lock as in the app's graph host).
void retireSnapshot(n60_graph *g, n60::SnapHeader *snap) {
    const uint32_t tail = g->retireTail.load(std::memory_order_relaxed);
    g->retireSlots[tail % kRetireSlots] = snap;  // room guaranteed by publish
    g->retireTail.store(tail + 1, std::memory_order_release);
#ifdef N60_GRAPH_PROFILE
    if (g->debugRetired != nullptr) g->debugRetired(g->debugRetiredContext, snap == g->liveSnap.load(std::memory_order_relaxed) ? 1u : 0u);
#endif
}

// Realtime thread: `next` is the live graph from here on, for the render and for the readers; the old one retires.
void makeLive(n60_graph *g, n60::SnapHeader *next) {
    n60::SnapHeader *old = g->current;
    g->current = next;
    g->liveSnap.store(next, std::memory_order_release);
    g->liveEpoch.store(next->epoch, std::memory_order_release);
    g->latency.store(n60::snapshotLatency(next), std::memory_order_relaxed);
    retireSnapshot(g, old);
}

float loadFloat(const std::atomic<uint32_t> &a) {
    const uint32_t bits = a.load(std::memory_order_relaxed);
    float f;
    std::memcpy(&f, &bits, sizeof f);
    return f;
}

void storeFloat(std::atomic<uint32_t> &a, float f) {
    uint32_t bits;
    std::memcpy(&bits, &f, sizeof bits);
    a.store(bits, std::memory_order_relaxed);
}

bool hasDenoiser(const n60::SnapHeader *h) {
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        if (n60::stages(h)[i].kind == N60_STAGE_DENOISER) return true;
    }
    return false;
}

// Copies the used part of a denoiser state (the header and three arrays of fftSize / 2 + 1 floats).
void copyDenoiserState(n60_denoiser_state *dst, const n60_denoiser_state *src) {
    const size_t bins = src->fftSize / 2 + 1;
    std::memcpy(dst, src, offsetof(n60_denoiser_state, noise));
    std::memcpy(dst->noise, src->noise, sizeof(float) * bins);
    std::memcpy(dst->adaptiveMin, src->adaptiveMin, sizeof(float) * bins);
    std::memcpy(dst->captureSum, src->captureSum, sizeof(float) * bins);
}

bool validFft(uint32_t n) { return n == 1024 || n == 2048 || n == 4096; }

// Realtime thread: `next` starts running next to (or in place of) `cur`. Its denoiser starts from the live
// stage's profile, or from the parked one when the live snapshot had no stage.
void carryDenoiserIn(n60_graph *g, n60::SnapHeader *cur, n60::SnapHeader *next) {
    if (!hasDenoiser(next)) return;
    if (n60::dspDenoiserCarry(cur, next)) return;
    if (!hasDenoiser(cur) && g->parked.fftSize != 0) n60::dspDenoiserImport(next, &g->parked);
}

// Realtime thread: `next` is now the live snapshot and `old` stops. A stage that disappears parks its profile,
// a parked profile is updated with the kernel's "denoiser off" bookkeeping, and a stage that came back owns it.
void settleDenoiser(n60_graph *g, n60::SnapHeader *old, n60::SnapHeader *next) {
    if (hasDenoiser(next)) {
        g->parked.fftSize = 0;
        return;
    }
    if (hasDenoiser(old)) {
        n60::shedSettleHeld(old);  // G68: a denoiser caught mid-restore parks its held profile, not a half-reset one
        if (!n60::dspDenoiserExport(old, &g->parked)) g->parked.fftSize = 0;
    }
    if (next->parkFftSize != 0) {
        n60::denoiserParkedApplyView(&g->parked, next->parkFftSize, next->parkRevision, next->parkCommand);
    }
}

// Realtime thread: the running state of the small stages (rider, cleanup, image, de-ess, loudness, multiband) of `to`
// starts from `from`'s, which must be at the same tick. Bounded copies, no allocation; returns the bytes copied.
uint64_t carrySmallState(n60::SnapHeader *from, n60::SnapHeader *to, bool planShedRings = true) {
    uint64_t bytes = n60::systemRiderCarry(from, to);  // ABI v12
    bytes += n60::cleanupCarry(from, to);              // E6 S12f2: cleanup, image and de-ess state
    bytes += n60::imageCarry(from, to);
    bytes += n60::loudnessCarry(from, to);             // E6 S12h: loudness and multiband running state (G16, G21)
    bytes += n60::multibandCarry(from, to);
    bytes += n60::restoreCarry(from, to);
    bytes += n60::expanderCarry(from, to);             // ABI v41: the expander lookahead rings
    bytes += n60::carryInputOvers(from, to);           // ABI v44: input-over totals
    bytes += n60::shedCarry(from, to, planShedRings);                 // ABI v54: shed rings (last: it may reset a stage the others carried)
    return bytes;
}

// Realtime thread, no allocation: which law the fade from `live` to `next` uses. `live` may be older than the graph `next` was
// described against (an edit in between was superseded, refused or cancelled), so every edit since `live` counts: any one that
// changes the programme makes it equal-power, and any one that asked for equal delays makes it linear only when the two graphs
// that are really heard delay every lane alike. A delay edit still in the mailbox for `next` is not seen yet; at worst that one
// fade takes the other law.
bool fadesLinearly(const n60::SnapHeader *live, const n60::SnapHeader *next) N60_RT_NONBLOCKING {
    if (live->epoch < next->unlikeEpoch) return false;
    if (live->epoch >= next->delayCheckEpoch) return true;
    uint32_t a[N60_GRAPH_MAX_CHANNELS], b[N60_GRAPH_MAX_CHANNELS];
    n60::snapshotLaneLatency(live, live->stageCount, a);
    n60::snapshotLaneLatency(next, next->stageCount, b);
    return std::memcmp(a, b, sizeof a) == 0;
}

// Realtime thread, just before `current` retires: its unread meter and limiter readings go to its successor (E38 S49, G192).
void handOnReadings(n60_graph *g, n60::SnapHeader *next) N60_RT_NONBLOCKING {
    g->rtBudget -= std::min(g->rtBudget, n60::foldReadings(g->current, next));
}

// Realtime thread: take a published snapshot. A fade-less snapshot replaces the live one at once;
// otherwise it starts a rebuild. While a rebuild runs the next published snapshot waits in pending.
void adopt(n60_graph *g) {
    if (g->incoming != nullptr) return;
    if (g->pending.load(std::memory_order_relaxed) == nullptr) return;
    n60::SnapHeader *next = g->pending.exchange(nullptr, std::memory_order_acq_rel);
    if (next == nullptr) return;
    n60::shedSettleHeld(g->current);  // G68: a denoiser caught mid-restore hands its held profile to the carry and the park
    carryDenoiserIn(g, g->current, next);
    // ABI v10: a FIR stage that is unchanged keeps its running state; one that is new or changed needs its whole
    // tap length of silent history before it is heard.
    // G38: the small state carries (rider, cleanup, image and de-ess) are charged to this callback's bulk-copy budget
    // before the FIR carry decides how much it can copy now, so the whole adopt() stays within the allowance.
    const uint64_t smallCarryBytes = carrySmallState(g->current, next);
    g->smallCarryBytes = smallCarryBytes;
    g->rtBudget -= std::min(g->rtBudget, smallCarryBytes);
    bool carryPending = false;
    const uint32_t firWarm = n60::dspFirCarry(g->current, next, next->fadeFrames != 0, &carryPending, &g->rtBudget);
    // G121: the heard shed rings are copied within what is left of this callback's allowance; the rest runs over the next
    // callbacks with the outgoing snapshot kept live (a fade-less publish becomes a deferred swap).
    bool shedPending = false;
    {
        const uint64_t copied = n60::shedRingStep(g->current, next, g->rtBudget, &shedPending);
        g->ringCopyNow += copied;
        g->rtBudget -= std::min(g->rtBudget, copied);
    }
    // A fade-less snapshot replaces the live one at once, unless a FIR lane is too large to copy within this
    // callback's budget (E9 S2b): then it runs next to the live one in lockstep, is swapped in without a fade
    // when the copy and settle are done, and is never refused for CPU.
    const bool deferred = next->fadeFrames == 0 && (carryPending || shedPending);
    // MIMO treatment goes silent in whichever instance is replaced and stays so until the host disarms and re-arms it.
    n60::mimoRebuildMute(next, true);
    if (next->fadeFrames == 0 && !deferred) {
        settleDenoiser(g, g->current, next);
        handOnReadings(g, next);
        if (g->readingsLeft != 0) n60::releaseReadings(next);
        g->readingsLeft = 0;
        makeLive(g, next);
        return;
    }
    g->incoming = next;
    g->rebuildPlayed = 0;
    g->readingsApart = n60::beginReadings(g->current, next);  // E38 S50 (G196)
    g->fadeLinear = fadesLinearly(g->current, next);
    const uint32_t latency = n60::snapshotLatency(next);
    const uint32_t cap = static_cast<uint32_t>(std::min(g->sampleRate, 4.0e6));
    g->warmLeft = deferred ? firWarm : std::max({next->rampFrames, std::min(latency, cap), firWarm});
    g->carry = n60::FirCarryCursor{0, 0, 0, g->current->historyEpoch, next->historyEpoch};
    g->carryActive = carryPending;
    g->shedCarryActive = shedPending;
    g->firDeferred = carryPending;
    g->reCarried = false;
    g->fadePos = 0;
    g->warmSeconds = 0.0;
    g->warmCost = 0.0;
    // Live ANC injection goes silent in both instances for the whole rebuild and stays so until the host
    // re-arms it with a new revision.
    // Mute both instances; the count is the larger of the two (the same stage in each is one stage).
    g->ancStages = std::max(n60::systemRebuildMute(g->current, false), n60::systemRebuildMute(next, true));
    g->mimoStages = std::max(n60::mimoRebuildMute(g->current, false), n60::mimoRebuildMute(next, true));
    g->phase = 1;
    g->rbAnc.store(g->ancStages, std::memory_order_relaxed);
    g->rbState.store(1, std::memory_order_release);
}

void finishRebuild(n60_graph *g, uint32_t result) {
    // result: 1 completed (incoming becomes live), 2 refused for CPU budget, 3 cancelled on non-finite output.
    // What a completed or cancelled fade counted ahead, or an earlier rebuild left over. Refused: the new graph was never heard.
    if (result != 2) g->readingsLeft = std::max(g->readingsLeft, g->readingsApart);
    if (result == 1) {
        settleDenoiser(g, g->current, g->incoming);
        handOnReadings(g, g->incoming);
        if (g->readingsLeft == 0) n60::releaseReadings(g->incoming);
        makeLive(g, g->incoming);
        g->rbCompleted.fetch_add(1, std::memory_order_relaxed);
    } else {
        if (g->readingsLeft == 0) n60::releaseReadings(g->current);
        g->failedEpoch.store(g->incoming->epoch, std::memory_order_release);  // before the retire is visible
        retireSnapshot(g, g->incoming);
        (result == 2 ? g->rbRefused : g->rbCancelled).fetch_add(1, std::memory_order_relaxed);
    }
    g->incoming = nullptr;
    g->carryActive = false;
    g->shedCarryActive = false;
    g->phase = 0;
    g->mimoStages = 0;
    g->ancStages = 0;  // rbAnc keeps the count from the last rebuild
    g->rbLast.store(result, std::memory_order_relaxed);
    g->rbState.store(0, std::memory_order_release);
}

// Realtime thread (E9 S2b). The two instances no longer see the same input at a lazily carried FIR stage (a parameter
// of a stage upstream of it was posted during the copy window), so the history being copied would not be what the
// incoming lane would hold. Give the carry up: the incoming FIR lanes drop their history (the epoch bump ends the
// copy and resets the lanes) and the swap waits for the full tap-length warm instead.
void abandonCarry(n60_graph *g) {
    g->carryActive = false;
    g->incoming->historyEpoch++;
    g->warmLeft = std::max(g->warmLeft, n60::dspFirHistoryFrames(g->incoming));
    g->carryAbandoned.fetch_add(1, std::memory_order_relaxed);
}

// Realtime thread: coalesce the mailbox (latest wins), then the stages see only targets.
// At most kDrainCap records are taken per block so a flood cannot stretch a callback; the rest wait. A PEQ stage's run
// of records is not cut there (E33 G124: the halves of a prepared biquad must arrive together), up to kJoinCap more.
void drainMailbox(n60_graph *g) {
    uint32_t head = g->mailHead.load(std::memory_order_relaxed);
    const uint32_t tail = g->mailTail.load(std::memory_order_acquire);
    if (head == tail) return;
    const uint32_t newest = g->incoming != nullptr ? g->incoming->epoch : g->current->epoch;
    uint64_t applied = 0, dropped = 0;
    bool delayChanged = false;
    bool upstreamPost = false;  // E9 S2b: a post that changes what a lazily carried FIR stage hears
    uint32_t taken = 0;
    bool joined = false;
    while (head != tail && (taken < kDrainCap || (joined && taken < kDrainCap + kJoinCap))) {
        const MailboxRecord &rec = g->mailbox[head % kMailboxSlots];
        // Aimed at a snapshot published after this block adopted one: leave it for the
        // block that adopts that snapshot.
        // (A record aimed at a refused or cancelled epoch is dead: it falls through and is dropped.)
        if (rec.epoch > newest && rec.epoch > g->failedEpoch.load(std::memory_order_relaxed)) break;
        joined = rec.joinsNext != 0;
        ++head;
        ++taken;
        n60::SnapHeader *target = rec.epoch == g->current->epoch                         ? g->current
                                  : (g->incoming != nullptr && rec.epoch == g->incoming->epoch) ? g->incoming
                                                                                         : nullptr;
        bool latency = false;
        if (target != nullptr && n60::applyParam(target, rec.stageId, rec.paramIndex, rec.value, &latency)) {
            ++applied;
            if (latency && target == g->current) delayChanged = true;
            if (g->carryActive && n60::dspFirCarryUpstream(g->incoming, rec.stageId)) upstreamPost = true;
        } else {
            ++dropped;
        }
    }
    g->mailHead.store(head, std::memory_order_release);
    if (applied) g->paramsApplied.fetch_add(applied, std::memory_order_relaxed);
    if (dropped) g->paramsDropped.fetch_add(dropped, std::memory_order_relaxed);
    if (delayChanged) g->latency.store(n60::snapshotLatency(g->current), std::memory_order_relaxed);
    if (upstreamPost) abandonCarry(g);
}

bool allFinite(const float *p, uint32_t n) {
    for (uint32_t i = 0; i < n; ++i) {
        if (!std::isfinite(p[i])) return false;
    }
    return true;
}

// Realtime thread, after a block outside a rebuild.
void settleBlock(n60_graph *g, uint32_t frames) N60_RT_NONBLOCKING {
    if (g->readingsLeft == 0) return;
    n60::settleReadings(g->current);
    g->readingsLeft -= std::min(g->readingsLeft, frames);
    if (g->readingsLeft == 0) n60::releaseReadings(g->current);
}

// Realtime thread: one block while a rebuild is in flight. `out` holds the pre-stage lanes.
void rebuildBlock(n60_graph *g, float *const *out, uint32_t frames) {
    const uint32_t outCount = g->outputChannels;
    const float budget = loadFloat(g->cpuBudgetBits);
    const bool timed = g->phase == 1 && budget > 0.0f && g->incoming->fadeFrames != 0;
    std::chrono::steady_clock::time_point t0{};  // epoch unless timed
    if (timed) t0 = n60::rtNow();

    const size_t bytes = static_cast<size_t>(frames) * sizeof(float);
    for (uint32_t c = 0; c < outCount; ++c) std::memcpy(g->scratchLane[c], out[c], bytes);
    if (g->ancStages != 0) {  // a revision that arrived during the rebuild is not a re-arm
        n60::systemRebuildMute(g->current, false);
        n60::systemRebuildMute(g->incoming, false);
    }
    if (g->mimoStages != 0) {
        n60::mimoRebuildMute(g->current, false);
        n60::mimoRebuildMute(g->incoming, false);
    }
    g->external.deltaFrames = 0;
    n60::runSnapshot(g->current, out, frames, g->sanitised, false, &g->jobs);
    n60::runSnapshot(g->incoming, g->scratchLane, frames, g->sanitised, true, &g->jobs);

    bool finite = true;
    for (uint32_t c = 0; finite && c < outCount; ++c) finite = allFinite(g->scratchLane[c], frames);
    // The new graph is heard only in a block of the fade that is not cancelled.
    g->rebuildPlayed += frames;
    n60::commitReadings(g->current, g->incoming, finite && g->phase == 2 && g->incoming->fadeFrames != 0, g->rebuildPlayed, frames);
    g->readingsLeft -= std::min(g->readingsLeft, frames);
    if (!finite) {
        finishRebuild(g, 3);
        return;
    }

    // The CPU cost of the block is what the two instances took to render it: read the clock before the carry copy
    // (E9 S2b), which is one-off bulk memory traffic and must not push the load over the refusal budget.
    double blockCost = 0.0;
    if (timed) blockCost = std::chrono::duration<double>(n60::rtNow() - t0).count();

    // Lazy FIR carry (E9 S2). Both instances have just rendered the same block, so they are at the same tick: copy
    // what is left of the budget of the outgoing lanes' bulk state, any order. The warm-up waits for it.
    if (g->carryActive) {
        bool done = false;
        const uint64_t left = g->rtBudget;
        g->rtBudget -= n60::dspFirCarryStep(g->current, g->incoming, g->carry, left, &done);
        if (done) g->carryActive = false;
    }
    if (g->shedCarryActive) {  // G121: at least a chunk per callback, so the copy always finishes
        bool pending = false;
        const uint64_t room = std::max<uint64_t>(g->rtBudget, n60::kShedMinChunk);
        const uint64_t copied = n60::shedRingStep(g->current, g->incoming, room, &pending);
        g->ringCopyNow += copied;
        g->rtBudget -= std::min(g->rtBudget, copied);
        g->shedCarryActive = pending;
    }

    if (g->phase == 1) {
        if (timed) {
            g->warmCost += blockCost;
            g->warmSeconds += static_cast<double>(frames) / g->sampleRate;
        }
        if (!g->carryActive) g->warmLeft -= std::min(g->warmLeft, frames);
        if (g->warmLeft == 0 && !g->carryActive && !g->shedCarryActive) {
            if (budget > 0.0f) {
                const double load = g->warmSeconds > 0.0 ? 100.0 * g->warmCost / g->warmSeconds : 0.0;
                storeFloat(g->rbCpuBits, static_cast<float>(load));
                if (load > static_cast<double>(budget)) {
                    finishRebuild(g, 2);
                    return;
                }
            }
            g->phase = 2;
            n60::hearReadings(g->current, g->incoming);
            g->rbState.store(2, std::memory_order_release);
        }
        return;
    }

    // Equal-power crossfade: old * cos + new * sin, advanced by rotation so no trig per sample.
    const uint32_t fade = g->incoming->fadeFrames;
    if (fade == 0) {  // deferred fade-less snapshot: the incoming instance is heard from now on
        // G38: stages downstream of the lazily carried FIR ran on the incoming side's not-yet-warm FIR output, so their
        // running state drifted from the live one's. Both instances have just rendered the same block (same tick):
        // carry the small stage state again, then hear the live instance for this block and the incoming from the next.
        // It waits for a callback whose allowance covers the copy (a block too small for it swaps regardless).
        if (!g->reCarried) {
            if (g->rtBudget < g->smallCarryBytes && g->rtBudgetStart >= g->smallCarryBytes) return;
            g->rtBudget -= std::min(g->rtBudget, carrySmallState(g->current, g->incoming, g->firDeferred));
            g->reCarried = true;
            // G121: the carry plans the heard shed rings again (a stage downstream of the lazy FIR wrote its ring from the
            // not-yet-warm output); the swap waits for that copy, spread like the first.
            bool pending = false;
            const uint64_t copied = n60::shedRingStep(g->current, g->incoming, g->rtBudget, &pending);
            g->ringCopyNow += copied;
            g->rtBudget -= std::min(g->rtBudget, copied);
            g->shedCarryActive = pending;
        }
        if (g->shedCarryActive) return;
        finishRebuild(g, 1);
        return;
    }
    const double halfPi = 1.5707963267948966;
    const double step = halfPi / static_cast<double>(fade);
    const double cd = std::cos(step), sd = std::sin(step);
    const uint32_t pos = g->fadePos;
    const uint32_t active = pos >= fade ? 0u : std::min(frames, fade - pos);
    if (g->fadeLinear) {
        // E27 S3b linear law for correlated old/new signals (an EQ bypass, A/B or audition switch):
        // old * (1 - t) + new * t keeps a shared component at constant gain, with no equal-power bump.
        const double inv = 1.0 / static_cast<double>(fade);
        for (uint32_t c = 0; c < outCount; ++c) {
            float *dst = out[c];
            const float *nw = g->scratchLane[c];
            for (uint32_t i = 0; i < active; ++i) {
                const double t = static_cast<double>(pos + i) * inv;
                dst[i] = static_cast<float>(dst[i] * (1.0 - t) + nw[i] * t);
            }
            if (active < frames) std::memcpy(dst + active, nw + active, sizeof(float) * (frames - active));
        }
        g->fadePos = pos + frames;
        if (g->fadePos >= fade) finishRebuild(g, 1);
        return;
    }
    for (uint32_t c = 0; c < outCount; ++c) {
        float *dst = out[c];
        const float *nw = g->scratchLane[c];
        double cs = std::cos(step * pos), sn = std::sin(step * pos);
        for (uint32_t i = 0; i < active; ++i) {
            dst[i] = static_cast<float>(dst[i] * cs + nw[i] * sn);
            const double c2 = cs * cd - sn * sd;
            sn = sn * cd + cs * sd;
            cs = c2;
        }
        if (active < frames) std::memcpy(dst + active, nw + active, sizeof(float) * (frames - active));
    }
    g->fadePos = pos + frames;
    if (g->fadePos >= fade) finishRebuild(g, 1);
}

bool sameFixed(const n60_graph *g, const n60_graph_desc *d) {
    return d->sampleRate == g->sampleRate && d->maxBlockFrames == g->maxBlockFrames &&
           d->inputChannels == g->inputChannels && d->outputChannels == g->outputChannels;
}

// Control thread. The queueing half of a publish (E23 S6): stamps a built snapshot with the graph's next epoch and its
// rebuild policy and makes it the pending one; a pending snapshot it supersedes never reached the realtime thread.
void queueSnapshot(n60_graph *g, n60::SnapHeader *snap) {
    snap->epoch = g->nextEpoch++;
    snap->external = &g->external;
    snap->rtBudget = &g->rtBudget;
    snap->fadeFrames = g->fadeFrames;
    if (g->fadeLaw == 0) g->unlikeEpoch = snap->epoch;
    if (g->fadeLaw == 2) g->delayCheckEpoch = snap->epoch;
    snap->unlikeEpoch = g->unlikeEpoch;
    snap->delayCheckEpoch = g->delayCheckEpoch;
    g->latest = snap;
    g->publishedEpoch.store(snap->epoch, std::memory_order_release);
    n60::SnapHeader *superseded = g->pending.exchange(snap, std::memory_order_acq_rel);
    n60::freeSnapshot(superseded);
}

}  // namespace

// E23 S6: a snapshot built by n60_graph_prepare, with the fixed shape it was built for.
struct n60_graph_prepared {
    n60::SnapHeader *snap = nullptr;
    double sampleRate = 0;
    uint32_t maxBlockFrames = 0, inputChannels = 0, outputChannels = 0;
};

extern "C" {

uint32_t n60_graph_abi_version(void) { return N60_GRAPH_ABI_VERSION; }

int n60_graph_denoiser_export(n60_graph *g, n60_denoiser_state *out) {
    if (g == nullptr || out == nullptr) return 0;
    if (n60::dspDenoiserExport(g->current, out)) return 1;
    if (g->parked.fftSize == 0) return 0;
    copyDenoiserState(out, &g->parked);
    return 1;
}

void n60_graph_invalidate_history(n60_graph *g) N60_RT_NONBLOCKING {
    if (g == nullptr) return;
    g->current->historyEpoch++;
    if (g->incoming != nullptr) g->incoming->historyEpoch++;
    // A published snapshot not adopted yet is only ever taken on this (realtime) thread, so bumping it is race-free.
    n60::SnapHeader *waiting = g->pending.load(std::memory_order_acquire);
    if (waiting != nullptr) waiting->historyEpoch++;
}

uint32_t n60_graph_history_frames(n60_graph *g) {
    if (g == nullptr) return 0;
    uint32_t frames = n60::dspFirHistoryFrames(g->current);
    frames = std::max(frames, n60::dspFirHistoryFrames(g->incoming));
    return std::max(frames, n60::dspFirHistoryFrames(g->pending.load(std::memory_order_acquire)));
}

void n60_graph_denoiser_import(n60_graph *g, const n60_denoiser_state *in) {
    if (g == nullptr || in == nullptr) return;
    const bool live = n60::dspDenoiserImport(g->current, in);
    if (g->incoming != nullptr) n60::dspDenoiserImport(g->incoming, in);
    if (live) return;
    if (in->fftSize == 0 || !validFft(in->fftSize)) {
        g->parked.fftSize = 0;
    } else {
        copyDenoiserState(&g->parked, in);
    }
}

n60_status n60_graph_build(const n60_graph_desc *desc, n60_graph **outGraph) {
    if (outGraph == nullptr) return N60_STATUS_BAD_ARGUMENT;
    *outGraph = nullptr;
    if (desc == nullptr) return N60_STATUS_BAD_ARGUMENT;
    n60::SnapHeader *snap = nullptr;
    const n60_status st = n60::buildSnapshot(*desc, 1, &snap);
    if (st != N60_STATUS_OK) return st;
    n60_graph *g = new (std::nothrow) n60_graph;
    if (g == nullptr) {
        n60::freeSnapshot(snap);
        return N60_STATUS_OUT_OF_MEMORY;
    }
    snap->external = &g->external;
    snap->rtBudget = &g->rtBudget;
    g->sampleRate = desc->sampleRate;
    g->maxBlockFrames = desc->maxBlockFrames;
    g->inputChannels = desc->inputChannels;
    g->outputChannels = desc->outputChannels;
    g->scratch = new (std::nothrow) float[static_cast<size_t>(desc->outputChannels) * desc->maxBlockFrames];
    if (g->scratch == nullptr) {
        n60::freeSnapshot(snap);
        delete g;
        return N60_STATUS_OUT_OF_MEMORY;
    }
    for (uint32_t c = 0; c < desc->outputChannels; ++c) {
        g->scratchLane[c] = g->scratch + static_cast<size_t>(c) * desc->maxBlockFrames;
    }
    {   // E20 S5: one FFT scratch per thread that may run a job (the calling thread and the workers)
        const size_t each = (n60::dspFirScratchBytes() + 63) & ~size_t(63);
        g->jobs.scratchBase = new (std::nothrow) uint8_t[each * (N60_GRAPH_MAX_WORKERS + 1) + 64];
        if (g->jobs.scratchBase == nullptr) {
            delete[] g->scratch;
            n60::freeSnapshot(snap);
            delete g;
            return N60_STATUS_OUT_OF_MEMORY;
        }
        uint8_t *base = g->jobs.scratchBase + ((64 - (reinterpret_cast<uintptr_t>(g->jobs.scratchBase) & 63)) & 63);
        for (uint32_t k = 0; k <= N60_GRAPH_MAX_WORKERS; ++k) g->jobs.scratch[k] = base + k * each;
        // E20 S10b: the lane-parallel PROTECTION keeps one chunk of oversampled samples per lane between its steps
        g->jobs.protHi = new (std::nothrow) float[static_cast<size_t>(N60_GRAPH_MAX_CHANNELS) * n60::kProtParRow];
        if (g->jobs.protHi == nullptr) {
            delete[] g->jobs.scratchBase;
            delete[] g->scratch;
            n60::freeSnapshot(snap);
            delete g;
            return N60_STATUS_OUT_OF_MEMORY;
        }
    }
    g->fadeFrames = static_cast<uint32_t>(std::lround(0.020 * desc->sampleRate));
    g->parked.fftSize = 0;
    if (!hasDenoiser(snap)) settleDenoiser(g, snap, snap);
    g->current = snap;
    g->latest = snap;
    g->liveSnap.store(snap, std::memory_order_relaxed);
    g->liveEpoch.store(1, std::memory_order_relaxed);
    g->publishedEpoch.store(1, std::memory_order_relaxed);
    g->latency.store(n60::snapshotLatency(snap), std::memory_order_relaxed);
    *outGraph = g;
    return N60_STATUS_OK;
}

n60_status n60_graph_prepare(const n60_graph_desc *desc, n60_graph_prepared **outPrepared) {
    if (outPrepared == nullptr) return N60_STATUS_BAD_ARGUMENT;
    *outPrepared = nullptr;
    if (desc == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (desc->abiVersion != N60_GRAPH_ABI_VERSION || desc->structSize != sizeof(n60_graph_desc)) {
        return N60_STATUS_ABI_MISMATCH;
    }
    n60_graph_prepared *p = new (std::nothrow) n60_graph_prepared;
    if (p == nullptr) return N60_STATUS_OUT_OF_MEMORY;
    // The epoch is a placeholder: n60_graph_publish_prepared stamps the graph's next one (buildSnapshot reads it nowhere else).
    const n60_status st = n60::buildSnapshot(*desc, 0, &p->snap);
    if (st != N60_STATUS_OK) {
        delete p;
        return st;
    }
    p->sampleRate = desc->sampleRate;
    p->maxBlockFrames = desc->maxBlockFrames;
    p->inputChannels = desc->inputChannels;
    p->outputChannels = desc->outputChannels;
    *outPrepared = p;
    return N60_STATUS_OK;
}

n60_status n60_graph_publish_prepared(n60_graph *g, n60_graph_prepared *p) {
    if (g == nullptr || p == nullptr || p->snap == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (p->sampleRate != g->sampleRate || p->maxBlockFrames != g->maxBlockFrames || p->inputChannels != g->inputChannels ||
        p->outputChannels != g->outputChannels) {
        return N60_STATUS_BAD_ARGUMENT;
    }
    if (retireOccupancy(g) > kRetireSlots - 3) return N60_STATUS_QUEUE_FULL;
    queueSnapshot(g, p->snap);
    p->snap = nullptr;
    delete p;
    return N60_STATUS_OK;
}

n60_status n60_graph_validate(const n60_graph_desc *desc) {
    if (desc == nullptr) return N60_STATUS_BAD_ARGUMENT;
    return n60::checkDesc(*desc);
}

void n60_graph_prepared_free(n60_graph_prepared *p) {
    if (p == nullptr) return;
    n60::freeSnapshot(p->snap);
    delete p;
}

n60_status n60_graph_publish(n60_graph *g, const n60_graph_desc *desc) {
    if (g == nullptr || desc == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (desc->abiVersion != N60_GRAPH_ABI_VERSION || desc->structSize != sizeof(n60_graph_desc)) {
        return N60_STATUS_ABI_MISMATCH;
    }
    if (!sameFixed(g, desc)) return N60_STATUS_BAD_ARGUMENT;
    // While this runs the realtime thread can retire at most three snapshots before the next publish check:
    // a cancelled/completed incoming, the old current of an immediate adoption, and the previous pending.
    static_assert(kRetireSlots >= 8, "retire ring must cover the reserve");
    if (retireOccupancy(g) > kRetireSlots - 3) return N60_STATUS_QUEUE_FULL;
    n60::SnapHeader *snap = nullptr;
    const n60_status st = n60::buildSnapshot(*desc, 0, &snap);
    if (st != N60_STATUS_OK) return st;
    queueSnapshot(g, snap);
    return N60_STATUS_OK;
}

uint32_t n60_graph_collect(n60_graph *g) {
    if (g == nullptr) return 0;
    uint32_t head = g->retireHead.load(std::memory_order_relaxed);
    const uint32_t tail = g->retireTail.load(std::memory_order_acquire);
    syncLatest(g);  // after reading tail: any snapshot about to be freed is no longer `latest`
    uint32_t freed = 0;
    while (head != tail) {
        n60::freeSnapshot(g->retireSlots[head % kRetireSlots]);
        g->retireSlots[head % kRetireSlots] = nullptr;
        ++head;
        ++freed;
    }
    g->retireHead.store(head, std::memory_order_release);
    if (freed) g->snapshotsRetired.fetch_add(freed, std::memory_order_relaxed);
    return freed;
}

static uint32_t idleHoldFrames(const n60_graph *g) N60_RT_NONBLOCKING {
    const uint32_t floorFrames = static_cast<uint32_t>(g->sampleRate * n60::kIdleMinHoldSeconds + 0.5);
    return std::max(g->current->idleTailFrames, floorFrames);
}

// E23 S5a: idle bookkeeping, realtime thread. Returns the blockers seen (0 = none). Called only while the policy is on, or on
// the block that turns it off.
static uint32_t idleBeforeRender(n60_graph *g, bool policy, bool silentInput, uint32_t mailBefore, uint32_t frames) N60_RT_NONBLOCKING {
    const auto restart = [g] {
        g->idleOn = false;
        g->idleSilentFrames = 0;
    };
    if (policy != g->idleArmed) {  // switched on or off: start from rendering, with tails for the live parameters
        g->idleArmed = policy;
        restart();
        g->idleSeen = nullptr;
        if (!policy) {
            g->idleOnMirror.store(0, std::memory_order_relaxed);
            return 0;
        }
    }
    if (g->idleSeen != g->current) {  // new snapshot adopted
        g->idleSeen = g->current;
        n60::idleComputeTails(g->current);
        restart();
    } else if (g->mailHead.load(std::memory_order_relaxed) != mailBefore) {  // a record was applied: live targets moved
        if (n60::idleRefreshTails(g->current)) restart();  // only the stages whose parameters changed are re-derived
    }
    uint32_t blockers = 0;
    if (g->incoming != nullptr) {
        blockers = N60_IDLE_BLOCK_REBUILD;
    } else if (silentInput) {
        blockers = n60::idleBlockers(g->current);
    }
    if (!silentInput || blockers != 0) {
        restart();
    } else {
        g->idleSilentFrames = g->idleSilentFrames > 0xffffffffu - frames ? 0xffffffffu : g->idleSilentFrames + frames;
    }
    g->idleLastBlockers = blockers;
    g->idleBlockersMirror.store(blockers, std::memory_order_relaxed);
    g->idleTailMirror.store(g->current->idleTailFrames, std::memory_order_relaxed);
    g->idleHoldMirror.store(idleHoldFrames(g), std::memory_order_relaxed);
    g->idleSilentMirror.store(g->idleSilentFrames, std::memory_order_relaxed);
    g->idleOnMirror.store(g->idleOn ? 1u : 0u, std::memory_order_relaxed);
    return blockers;
}

// After a full render of a silent block: enter idle once the hold has elapsed and the output has already fallen to the bound.
static void idleAfterRender(n60_graph *g, bool silentInput, uint32_t blockers, float *const *out, uint32_t outCount, uint32_t frames) N60_RT_NONBLOCKING {
    if (!silentInput || blockers != 0 || g->incoming != nullptr || g->idleSilentFrames < idleHoldFrames(g)) return;
    if (n60::idleAtOrBelow(out, outCount, frames, g->current->idleEntryPeak)) {
        g->idleOn = true;
        g->idleEntries.store(g->idleEntries.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
        g->idleOnMirror.store(1, std::memory_order_relaxed);
    } else {
        g->idleRefused.store(g->idleRefused.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
    }
}

n60_status n60_graph_process(n60_graph *g, const float *const *in, float *const *out, uint32_t frames) N60_RT_NONBLOCKING {
    if (g == nullptr || in == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (frames > g->maxBlockFrames) return N60_STATUS_BAD_ARGUMENT;
    if (frames == 0) return N60_STATUS_OK;
    const uint32_t inCount = g->inputChannels;
    const uint32_t outCount = g->outputChannels;
    // Validate every pointer before touching any buffer, so an error never leaves a half-written block.
    for (uint32_t c = 0; c < outCount; ++c) {
        if (out[c] == nullptr || (c < inCount && in[c] == nullptr)) return N60_STATUS_BAD_ARGUMENT;
    }
    // E20 S2: subnormals flush to zero for the whole block; the caller's FP mode is restored on return.
    const n60::ScopedFlushToZero flushGuard;
    struct JobsGuard {  // E20 S5: the callback ends when this scope does, on every return path
        n60::JobHost &j;
        ~JobsGuard() { n60::jobHostEnd(j); }
    } jobsGuard{g->jobs};
    const auto loadStart = n60::rtNow();
    g->rtBudgetStart = g->rtBudget = rtBudgetFor(frames);
    g->ringCopyNow = 0;
    // E23 S5a: the silence test reads the input before the copy below (in and out may alias).
    const bool idlePolicy = g->idlePolicy.load(std::memory_order_relaxed) != 0;
    const bool silentInput = idlePolicy && n60::idleInputSilent(in, std::min(inCount, outCount), frames);
    const uint32_t mailBefore = g->mailHead.load(std::memory_order_relaxed);
    n60::SnapHeader *const liveBefore = g->current;
    adopt(g);
    drainMailbox(g);
    uint32_t idleBlockers = 0;
    if (idlePolicy || g->idleArmed) idleBlockers = idleBeforeRender(g, idlePolicy, silentInput, mailBefore, frames);
    // E23 S7a: a late block during a rebuild is the rebuild's cost; so is the block that adopted a fade-less snapshot (G68:
    // the adopt and its carries ran in it).
    const bool rebuilding = g->incoming != nullptr || g->current != liveBefore;
    const size_t bytes = static_cast<size_t>(frames) * sizeof(float);
    for (uint32_t c = 0; c < outCount; ++c) {
        float *dst = out[c];
        if (dst == nullptr) return N60_STATUS_BAD_ARGUMENT;
        if (c < inCount) {
            const float *src = in[c];
            if (src == nullptr) return N60_STATUS_BAD_ARGUMENT;
            if (src != dst) std::memmove(dst, src, bytes);
        } else {
            std::memset(dst, 0, bytes);
        }
    }
    if (g->idleOn) {
        // Exact-zero lanes: meters and taps, and (E23 S5e) the control state that has not finished settling. The test is on the
        // silence before this block, so the last block run is the first to reach the settle wait, as before S5e.
        const uint32_t silentBefore = g->idleSilentFrames - std::min(frames, g->idleSilentFrames);
        const uint32_t rendered = n60::runSnapshotIdle(g->current, out, frames, g->sanitised,
                                                       silentBefore < g->current->idleSettleFrames, g->jobs);
        g->idleRenders.store(g->idleRenders.load(std::memory_order_relaxed) + rendered, std::memory_order_relaxed);
        settleBlock(g, frames);
        g->idleBlocks.store(g->idleBlocks.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
    } else {
        if (g->incoming == nullptr) {
            n60::runSnapshot(g->current, out, frames, g->sanitised, false, &g->jobs);
            settleBlock(g, frames);
        } else {
            rebuildBlock(g, out, frames);
        }
        if (idlePolicy) idleAfterRender(g, silentInput, idleBlockers, out, outCount, frames);
    }
    g->budgetPeak.store(std::max(g->budgetPeak.load(std::memory_order_relaxed), g->rtBudgetStart - g->rtBudget),
                        std::memory_order_relaxed);
    g->ringCopyPeak.store(std::max(g->ringCopyPeak.load(std::memory_order_relaxed), g->ringCopyNow), std::memory_order_relaxed);
    {
        double busy = std::chrono::duration<double>(n60::rtNow() - loadStart).count();
        const double period = static_cast<double>(frames) / g->sampleRate;
#ifdef N60_GRAPH_PROFILE
        if (const uint64_t cb = g->debugCostBits.load(std::memory_order_relaxed); cb != 0) busy = std::bit_cast<double>(cb) * period;
#endif
        // E23 S7a: a late block took more than the deadline fraction of its period. No extra clock read.
        if (busy > static_cast<double>(loadFloat(g->deadlineBits)) * period) {
            std::atomic<uint64_t> &late = rebuilding ? g->lateBlocksInRebuild : g->lateBlocks;
            late.store(late.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
        }
        g->loadBusy += busy;
        g->loadPeriod += period;
        g->loadPeak = std::max(g->loadPeak, busy / period);
        ++g->loadBlocks;
        if (g->loadPeriod >= 1.0) {
            storeFloat(g->loadMeanBits, static_cast<float>(g->loadBusy / g->loadPeriod));
            storeFloat(g->loadPeakBits, static_cast<float>(g->loadPeak));
            g->loadWindowBlocks.store(g->loadBlocks, std::memory_order_release);
            g->loadBusy = g->loadPeriod = g->loadPeak = 0.0;
            g->loadBlocks = 0;
        }
    }
    return N60_STATUS_OK;
}

void n60_graph_set_idle_policy(n60_graph *g, uint32_t enabled) {
    if (g != nullptr) g->idlePolicy.store(enabled != 0 ? 1u : 0u, std::memory_order_relaxed);
}

n60_status n60_graph_get_idle_status(const n60_graph *g, n60_idle_status *out) {
    if (g == nullptr || out == nullptr || out->structSize < sizeof(n60_idle_status)) return N60_STATUS_BAD_ARGUMENT;
    std::memset(out, 0, sizeof *out);
    out->structSize = sizeof(n60_idle_status);
    out->policy = g->idlePolicy.load(std::memory_order_relaxed);
    out->idle = g->idleOnMirror.load(std::memory_order_relaxed);
    out->blockers = g->idleBlockersMirror.load(std::memory_order_relaxed);
    out->tailFrames = g->idleTailMirror.load(std::memory_order_relaxed);
    out->holdFrames = g->idleHoldMirror.load(std::memory_order_relaxed);
    out->silentFrames = g->idleSilentMirror.load(std::memory_order_relaxed);
    out->entries = g->idleEntries.load(std::memory_order_relaxed);
    out->idleBlocks = g->idleBlocks.load(std::memory_order_relaxed);
    out->refusedTail = g->idleRefused.load(std::memory_order_relaxed);
    return N60_STATUS_OK;
}

n60_status n60_graph_post_params(n60_graph *g, const n60_param_record *records, uint32_t count) {
    if (g == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (count == 0) return N60_STATUS_OK;
    if (records == nullptr) return N60_STATUS_BAD_ARGUMENT;
    syncLatest(g);
    // Validate the whole batch against the newest published snapshot first.
    for (uint32_t i = 0; i < count; ++i) {
        const n60_param_record &r = records[i];
        if (r.reserved != 0 || !std::isfinite(r.value)) return N60_STATUS_BAD_ARGUMENT;
        const n60::StageRec *stage = n60::findStage(g->latest, r.stageId);
        if (stage == nullptr) return N60_STATUS_BAD_ARGUMENT;
        const n60_status v = n60::validateParam(g->latest, *stage, r.paramIndex, r.value);
        if (v != N60_STATUS_OK) return v;
    }
    const uint32_t head = g->mailHead.load(std::memory_order_acquire);
    uint32_t tail = g->mailTail.load(std::memory_order_relaxed);
    if (count > kMailboxSlots - (tail - head)) return N60_STATUS_QUEUE_FULL;
    for (uint32_t i = 0; i < count; ++i) {
        const uint32_t joins = i + 1 < count && records[i + 1].stageId == records[i].stageId
            && n60::findStage(g->latest, records[i].stageId)->kind == N60_STAGE_PEQ;
        g->mailbox[tail % kMailboxSlots] = {records[i].stageId, records[i].paramIndex, records[i].value,
                                            g->latest->epoch, joins};
        ++tail;
    }
    g->mailTail.store(tail, std::memory_order_release);
    return N60_STATUS_OK;
}

n60_status n60_graph_read_meter(n60_graph *g, uint32_t stageId, uint32_t lane, float *peak, float *rms) {
    if (g == nullptr || peak == nullptr || rms == nullptr) return N60_STATUS_BAD_ARGUMENT;
    syncLatest(g);
    return n60::readMeter(g->liveSnap.load(std::memory_order_acquire), g->latest, stageId, lane, peak, rms) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_dynamics(n60_graph *g, uint32_t stageId, uint32_t lane, n60_dynamics_readback *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    constexpr uint32_t kV65Size = static_cast<uint32_t>(offsetof(n60_dynamics_readback, boostNowDb));
    constexpr uint32_t kV66Size = static_cast<uint32_t>(offsetof(n60_dynamics_readback, riderNowDb));
    const uint32_t size = out->structSize;
    if (size != sizeof(n60_dynamics_readback) && size != kV66Size && size != kV65Size) return N60_STATUS_ABI_MISMATCH;
    syncLatest(g);
    // The readers fill only what their kind has, so everything else reads 0; an older caller gets its own prefix.
    n60_dynamics_readback full;
    std::memset(&full, 0, sizeof full);
    if (!n60::readDynamics(g->liveSnap.load(std::memory_order_acquire), g->latest, stageId, lane, &full)) return N60_STATUS_BAD_ARGUMENT;
    full.structSize = size;
    std::memcpy(out, &full, size);
    return N60_STATUS_OK;
}

n60_status n60_graph_read_mains(n60_graph *g, uint32_t stageId, n60_mains_readback *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_mains_readback)) return N60_STATUS_ABI_MISMATCH;
    syncLatest(g);
    return n60::readMains(g->latest, stageId, out) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_denoiser(n60_graph *g, uint32_t stageId, n60_denoiser_readback *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_denoiser_readback)) return N60_STATUS_ABI_MISMATCH;
    syncLatest(g);
    return n60::readDenoiser(g->latest, stageId, out) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_gate(n60_graph *g, uint32_t stageId, n60_gate_readback *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_gate_readback)) return N60_STATUS_ABI_MISMATCH;
    syncLatest(g);
    return n60::readGate(g->latest, stageId, out) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_mimo(n60_graph *g, uint32_t stageId, n60_mimo_readback *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_mimo_readback)) return N60_STATUS_ABI_MISMATCH;
    syncLatest(g);
    return n60::readMimo(g->latest, stageId, out) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_multiband(n60_graph *g, uint32_t stageId, n60_multiband_readback *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_multiband_readback)) return N60_STATUS_ABI_MISMATCH;
    syncLatest(g);
    return n60::readMultiband(g->latest, stageId, out) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_restore(n60_graph *g, uint32_t stageId, n60_restore_readback *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_restore_readback)) return N60_STATUS_ABI_MISMATCH;
    syncLatest(g);
    return n60::readRestore(g->latest, stageId, out) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_loudness(n60_graph *g, uint32_t stageId, n60_loudness_readback *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_loudness_readback)) return N60_STATUS_ABI_MISMATCH;
    syncLatest(g);
    return n60::readLoudness(g->latest, stageId, out) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_over_range(n60_graph *g, uint32_t stageId, uint32_t lane, uint64_t *count) {
    if (g == nullptr || count == nullptr) return N60_STATUS_BAD_ARGUMENT;
    syncLatest(g);
    return n60::readOverRange(g->liveSnap.load(std::memory_order_acquire), g->latest, stageId, lane, count) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_input_overs(n60_graph *g, uint32_t stageId, uint32_t lane, uint64_t *count) {
    if (g == nullptr || count == nullptr) return N60_STATUS_BAD_ARGUMENT;
    syncLatest(g);
    // The live snapshot carries the running total; a published one not yet adopted starts at 0 until adopt() carries it, so
    // read the live one first (control thread: it is retired only by n60_graph_collect on this thread).
    n60::SnapHeader *live = g->liveSnap.load(std::memory_order_acquire);
    if (live != nullptr && n60::readInputOvers(live, stageId, lane, count)) return N60_STATUS_OK;
    return n60::readInputOvers(g->latest, stageId, lane, count) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_guard(n60_graph *g, uint32_t stageId, n60_guard_status *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_guard_status)) return N60_STATUS_ABI_MISMATCH;
    syncLatest(g);
    return n60::readGuardStatus(g->latest, stageId, out) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

n60_status n60_graph_read_capture(n60_graph *g, uint32_t stageId, uint32_t lane, uint64_t startSample, float *dst,
                                  uint32_t frames, uint64_t *written) {
    if (g == nullptr || (dst == nullptr && frames != 0)) return N60_STATUS_BAD_ARGUMENT;
    syncLatest(g);
    return n60::readCapture(g->latest, stageId, lane, startSample, dst, frames, written);
}

n60_status n60_graph_read_load(const n60_graph *g, n60_graph_load *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_graph_load)) return N60_STATUS_ABI_MISMATCH;
    out->windowBlocks = g->loadWindowBlocks.load(std::memory_order_acquire);
    out->meanLoad = out->windowBlocks != 0 ? loadFloat(g->loadMeanBits) : 0.0f;
    out->peakLoad = out->windowBlocks != 0 ? loadFloat(g->loadPeakBits) : 0.0f;
    out->deadlineFraction = loadFloat(g->deadlineBits);
    out->reserved = 0;
    out->lateBlocks = g->lateBlocks.load(std::memory_order_relaxed);
    out->lateBlocksInRebuild = g->lateBlocksInRebuild.load(std::memory_order_relaxed);
    return N60_STATUS_OK;
}

n60_status n60_graph_set_deadline_fraction(n60_graph *g, float fraction) {
    if (g == nullptr || !(fraction >= 0.5f && fraction <= 1.0f)) return N60_STATUS_BAD_ARGUMENT;
    storeFloat(g->deadlineBits, fraction);
    return N60_STATUS_OK;
}

n60_status n60_graph_read_shed(n60_graph *g, uint32_t stageId, uint32_t *outState) {
    if (g == nullptr || outState == nullptr) return N60_STATUS_BAD_ARGUMENT;
    syncLatest(g);
    // The live snapshot holds the state the listener hears (control thread: it is retired only by collect on this thread).
    n60::SnapHeader *live = g->liveSnap.load(std::memory_order_acquire);
    if (live != nullptr && n60::shedRead(live, stageId, outState)) return N60_STATUS_OK;
    return n60::shedRead(g->latest, stageId, outState) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

uint32_t n60_graph_stage_sheddable(uint32_t kind) { return n60::shedKindSheddable(kind) ? 1u : 0u; }

n60_status n60_graph_read_upmix(n60_graph *g, uint32_t stageId, n60_upmix_readback *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_upmix_readback)) return N60_STATUS_ABI_MISMATCH;
    syncLatest(g);
    // The live snapshot holds the state the listener hears (control thread: it is retired only by collect on this thread).
    const n60::SnapHeader *snap = g->liveSnap.load(std::memory_order_acquire);
    const n60::StageRec *r = snap != nullptr ? n60::findStage(snap, stageId) : nullptr;
    if (r == nullptr || r->kind != N60_STAGE_UPMIX) {
        snap = g->latest;
        r = snap != nullptr ? n60::findStage(snap, stageId) : nullptr;
    }
    if (r == nullptr || r->kind != N60_STAGE_UPMIX) return N60_STATUS_BAD_ARGUMENT;
    n60::upmixstage::read(snap, *r, out->state, out->strength, out->passMix, out->latencyFrames, out->laneCount,
                          out->passEngagements);
    return N60_STATUS_OK;
}

#ifdef N60_GRAPH_PROFILE
// E23 S7a test hook (graph_debug.hpp): compiled only with -DN60_GRAPH_PROFILE, like the profile hooks; absent from product builds.
void n60_graph_debug_set_render_cost(n60_graph *g, double ratio) {
    if (g != nullptr) g->debugCostBits.store(ratio > 0.0 ? std::bit_cast<uint64_t>(ratio) : 0u, std::memory_order_relaxed);
}
void n60_graph_debug_set_retired_hook(n60_graph *g, void (*hook)(void *, uint32_t), void *context) {
    if (g == nullptr) return;
    g->debugRetired = reinterpret_cast<void (*)(void *, uint32_t) N60_RT_NONBLOCKING>(hook);  // tests only: it may block
    g->debugRetiredContext = context;
}
#endif

void n60_graph_get_stats(const n60_graph *g, n60_graph_stats *s) {
    if (g == nullptr || s == nullptr) return;
    s->liveEpoch = g->liveEpoch.load(std::memory_order_acquire);
    s->publishedEpoch = g->publishedEpoch.load(std::memory_order_acquire);
    s->paramsApplied = g->paramsApplied.load(std::memory_order_relaxed);
    s->paramsDropped = g->paramsDropped.load(std::memory_order_relaxed);
    s->sanitisedSamples = g->sanitised.load(std::memory_order_relaxed);
    s->snapshotsRetired = g->snapshotsRetired.load(std::memory_order_relaxed);
}

uint64_t n60_graph_debug_rt_budget(uint32_t frames) { return rtBudgetFor(frames); }
uint32_t n60_graph_debug_carry_abandoned(const n60_graph *g) { return g == nullptr ? 0 : g->carryAbandoned.load(std::memory_order_relaxed); }
uint64_t n60_graph_debug_peak_ring_copy_bytes(const n60_graph *g) { return g == nullptr ? 0 : g->ringCopyPeak.load(std::memory_order_relaxed); }
uint64_t n60_graph_debug_peak_rt_bytes(const n60_graph *g) { return g == nullptr ? 0 : g->budgetPeak.load(std::memory_order_relaxed); }
uint64_t n60_graph_debug_idle_full_renders(const n60_graph *g) { return g == nullptr ? 0 : g->idleRenders.load(std::memory_order_relaxed); }

uint32_t n60_graph_debug_idle_settle_frames(const n60_graph *g) { return g == nullptr || g->current == nullptr ? 0 : g->current->idleSettleFrames; }
uint64_t n60_graph_debug_small_carry_bytes(const n60_graph *g) { return g == nullptr ? 0 : g->smallCarryBytes; }

n60_status n60_graph_set_workers(n60_graph *g, uint32_t workers) {
    if (g == nullptr || workers > N60_GRAPH_MAX_WORKERS) return N60_STATUS_BAD_ARGUMENT;
    g->jobs.workers.store(workers, std::memory_order_release);
    return N60_STATUS_OK;
}

n60_status n60_graph_set_wake(n60_graph *g, n60_graph_wake_fn wake, void *context) {
    if (g == nullptr) return N60_STATUS_BAD_ARGUMENT;
    g->jobs.wake.store(nullptr, std::memory_order_release);
    g->jobs.wakeContext = context;
    g->jobs.wake.store(wake, std::memory_order_release);
    return N60_STATUS_OK;
}

uint32_t n60_graph_worker_run(n60_graph *g, uint32_t workerIndex) {
    return g == nullptr ? 0u : n60::jobHostWorkerRun(g->jobs, workerIndex);
}

n60_status n60_graph_read_parallel(const n60_graph *g, n60_graph_parallel_stats *out) {
    if (g == nullptr || out == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (out->structSize != sizeof(n60_graph_parallel_stats)) return N60_STATUS_ABI_MISMATCH;
    const n60::JobHost &j = g->jobs;
    out->workers = j.workers.load(std::memory_order_relaxed);
    out->parallelPhases = j.parallelPhases.load(std::memory_order_relaxed);
    out->jobsOnWorkers = j.jobsOnWorkers.load(std::memory_order_relaxed);
    out->jobsOnCaller = j.jobsOnCaller.load(std::memory_order_relaxed);
    out->lateJoins = j.lateJoins.load(std::memory_order_relaxed);
    out->wakes = j.wakes.load(std::memory_order_relaxed);
    return N60_STATUS_OK;
}

void n60_graph_retire(n60_graph *g) {
    if (g == nullptr) return;
    g->jobs.workers.store(0, std::memory_order_release);  // best effort: workers must already be stopped and joined
    g->jobs.active.store(0, std::memory_order_release);
    n60_graph_collect(g);
    n60::freeSnapshot(g->pending.exchange(nullptr, std::memory_order_acq_rel));
    n60::freeSnapshot(g->incoming);
    n60::freeSnapshot(g->current);
    delete[] g->scratch;
    delete[] g->jobs.scratchBase;
    delete[] g->jobs.protHi;
    delete[] g->external.delta;
    delete g;
}

n60_status n60_graph_set_external_processor(n60_graph *g, n60_external_process_fn process, void *context,
                                            uint32_t channels) {
    if (g == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (process == nullptr) {
        g->external.fn.store(nullptr, std::memory_order_release);
        g->external.quiescent.store(nullptr, std::memory_order_release);
        return N60_STATUS_OK;
    }
    if (channels == 0 || channels > N60_GRAPH_MAX_CHANNELS || channels > g->outputChannels) return N60_STATUS_BAD_ARGUMENT;
    n60::ExternalSlot &x = g->external;
    x.fn.store(nullptr, std::memory_order_release);
    x.quiescent.store(nullptr, std::memory_order_release);  // a query belongs to the processor it was registered for
    if (x.delta == nullptr || x.channels < channels) {
        float *fresh = new (std::nothrow) float[static_cast<size_t>(channels) * g->maxBlockFrames]();
        if (fresh == nullptr) return N60_STATUS_OUT_OF_MEMORY;
        delete[] x.delta;
        x.delta = fresh;
    }
    x.deltaStride = g->maxBlockFrames;
    x.channels = channels;
    x.context = context;
    x.calls.store(0, std::memory_order_relaxed);
    x.faults.store(0, std::memory_order_relaxed);
    x.fn.store(process, std::memory_order_release);
    return N60_STATUS_OK;
}

n60_status n60_graph_set_external_quiescence(n60_graph *g, n60_external_quiescent_fn quiescent) {
    if (g == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (quiescent != nullptr && g->external.fn.load(std::memory_order_acquire) == nullptr) return N60_STATUS_BAD_ARGUMENT;
    g->external.quiescent.store(quiescent, std::memory_order_release);
    return N60_STATUS_OK;
}

void n60_graph_external_stats(const n60_graph *g, uint64_t *calls, uint64_t *faults) {
    if (calls != nullptr) *calls = g != nullptr ? g->external.calls.load(std::memory_order_relaxed) : 0;
    if (faults != nullptr) *faults = g != nullptr ? g->external.faults.load(std::memory_order_relaxed) : 0;
}

n60_status n60_graph_set_rebuild_options(n60_graph *g, const n60_rebuild_options *o) {
    if (g == nullptr || o == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (o->structSize != sizeof(n60_rebuild_options)) return N60_STATUS_ABI_MISMATCH;
    if (o->reserved > 2u || !std::isfinite(o->fadeMs) || !std::isfinite(o->cpuBudgetPercent) || o->fadeMs < 0.0f ||
        o->fadeMs > 500.0f || o->cpuBudgetPercent < 0.0f || o->cpuBudgetPercent > 1000.0f) {
        return N60_STATUS_BAD_ARGUMENT;
    }
    g->fadeFrames = o->fadeMs == 0.0f
                        ? 0u
                        : std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(o->fadeMs * 1e-3 * g->sampleRate)));
    g->fadeLaw = o->reserved;
    storeFloat(g->cpuBudgetBits, o->cpuBudgetPercent);
    return N60_STATUS_OK;
}

n60_status n60_graph_get_rebuild_status(const n60_graph *g, n60_rebuild_status *s) {
    if (g == nullptr || s == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (s->structSize != sizeof(n60_rebuild_status)) return N60_STATUS_ABI_MISMATCH;
    s->state = g->rbState.load(std::memory_order_acquire);
    s->lastResult = g->rbLast.load(std::memory_order_relaxed);
    s->ancStagesHeld = g->rbAnc.load(std::memory_order_relaxed);
    s->completed = g->rbCompleted.load(std::memory_order_relaxed);
    s->refused = g->rbRefused.load(std::memory_order_relaxed);
    s->cancelled = g->rbCancelled.load(std::memory_order_relaxed);
    s->lastWarmupCpuPercent = loadFloat(g->rbCpuBits);
    s->reserved = 0;
    return N60_STATUS_OK;
}

uint32_t n60_graph_latency_frames(const n60_graph *g) {
    return g == nullptr ? 0u : g->latency.load(std::memory_order_relaxed);
}

// ABI v57 (E31 S1). Off-thread: builds the snapshot as n60_graph_prepare does, walks it with the per-stage latency rule
// n60_graph_latency_frames uses (snapshot.cpp, stageAddedLatency) and frees it. Never called from the audio callback.
n60_status n60_graph_describe_latency(const n60_graph_desc *desc, n60_stage_latency *stages, uint32_t stageCapacity,
                                      uint32_t *pathFrames, n60_latency_report *report) {
    if (desc == nullptr || report == nullptr || report->structSize < sizeof(n60_latency_report)) return N60_STATUS_BAD_ARGUMENT;
    if (desc->abiVersion != N60_GRAPH_ABI_VERSION || desc->structSize != sizeof(n60_graph_desc)) return N60_STATUS_ABI_MISMATCH;
    if ((stages != nullptr || pathFrames != nullptr) && stageCapacity < desc->stageCount) return N60_STATUS_BAD_ARGUMENT;
    n60::SnapHeader *snap = nullptr;
    const n60_status st = n60::buildSnapshot(*desc, 0, &snap);
    if (st != N60_STATUS_OK) return st;
    uint32_t kinds[N60_GRAPH_MAX_STAGES];
    for (uint32_t i = 0; i < desc->stageCount && i < N60_GRAPH_MAX_STAGES; ++i) kinds[i] = desc->stages[i].kind;
    n60::describeSnapshotLatency(snap, kinds, stages, pathFrames, report);
    n60::freeSnapshot(snap);
    return N60_STATUS_OK;
}

namespace {

// A two-band FIR header word as a whole number in [0, limit]; false for NaN, infinity, a fraction or out of range.
bool headerWord(float value, double limit, uint64_t *out) {
    const double v = static_cast<double>(value);
    if (!std::isfinite(v) || v < 0 || v > limit || std::floor(v) != v) return false;
    *out = static_cast<uint64_t>(v);
    return true;
}

// The ring extent of one stage (n60_graph_impulse_extent_frames); false for an invalid two-band header.
bool stageRingExtent(const n60_stage_desc &stage, uint64_t *extent) {
    *extent = 0;
    switch (stage.kind) {
        case N60_STAGE_FIR:
        case N60_STAGE_ROOM_FIR:
        case N60_STAGE_SPEAKER_IR:
        case N60_STAGE_DRIVER_FIR:
            *extent = stage.paramCount;
            return true;
        case N60_STAGE_ROOM_FIR_TWO_BAND:
        case N60_STAGE_DRIVER_FIR_TWO_BAND: {
            const uint64_t count = stage.paramCount;
            if (count < 3) {
                *extent = count;
                return true;
            }
            if (stage.params == nullptr) return false;
            uint64_t factor = 0, full = 0, low = 0, pureDelay = 0;
            const double words = static_cast<double>(count - 3);
            if (!headerWord(stage.params[0], 32, &factor) || !headerWord(stage.params[1], words, &full) ||
                !headerWord(stage.params[2], words, &low) || full + low > count - 3)
                return false;
            if (count == 4 + full + low &&
                !headerWord(stage.params[3], static_cast<double>(N60_GRAPH_MAX_DELAY_FRAMES), &pureDelay))
                return false;
            *extent = full + pureDelay + low * (factor > 1 ? factor : 1);
            return true;
        }
        default:
            return true;
    }
}

}  // namespace

// E21 S15 part 3c (G101). Off-thread: checks the two-band headers, then describes the latency (a snapshot build).
n60_status n60_graph_impulse_extent_frames(const n60_graph_desc *desc, uint64_t *frames) {
    if (desc == nullptr || frames == nullptr) return N60_STATUS_BAD_ARGUMENT;
    *frames = 0;
    if (desc->abiVersion != N60_GRAPH_ABI_VERSION || desc->structSize != sizeof(n60_graph_desc)) return N60_STATUS_ABI_MISMATCH;
    if (desc->stageCount > N60_GRAPH_MAX_STAGES || (desc->stageCount > 0 && desc->stages == nullptr))
        return N60_STATUS_BAD_ARGUMENT;
    uint64_t extent = 0;
    for (uint32_t i = 0; i < desc->stageCount; ++i) {
        const n60_stage_desc &stage = desc->stages[i];
        if (stage.paramCount > 0 && stage.params == nullptr) return N60_STATUS_BAD_ARGUMENT;
        uint64_t one = 0;
        if (!stageRingExtent(stage, &one)) return N60_STATUS_BAD_ARGUMENT;
        extent += one;
    }
    n60_latency_report report{};
    report.structSize = sizeof(n60_latency_report);
    const n60_status st = n60_graph_describe_latency(desc, nullptr, 0, nullptr, &report);
    if (st != N60_STATUS_OK) return st;
    *frames = static_cast<uint64_t>(report.maxFrames) + extent;
    return N60_STATUS_OK;
}

}  // extern "C"
