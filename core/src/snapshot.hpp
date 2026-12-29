// libn60core topology snapshot (E6 S3, design note section 2).
//
// One snapshot is one arena allocation made on the control thread: header, stage
// table, parameter blocks and per-stage state (filter memory, delay lines, meters)
// all addressed by 32-bit offsets from the header, so there are no pointers inside.
// After publication only the realtime thread touches the mutable parts (state and
// parameter targets); meters are atomics the control thread may read.
#ifndef N60_CORE_SNAPSHOT_HPP
#define N60_CORE_SNAPSHOT_HPP

#include <algorithm>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>

#include "n60/graph.h"
#include "conv/nufir.hpp"
#include "jobs.hpp"
#include "platform/rt.hpp"
#include "platform/rt_libc.hpp"
#include "platform/rt_clock.hpp"

namespace n60 {

// E23 S9 (G113): stage kinds retired from the graph ABI. A retired number is never given to a new kind: the description
// checks refuse it before any per-kind rule (rankOf returns 0), so a stage added on one of these numbers would fail its own
// first build, and test_idle and test_system check the refusal at the current N60_GRAPH_ABI_VERSION.
//   20  SYMMETRY (listening symmetry), retired in ABI v55 (G104)
//   50  DELTA_CAPTURE, 51 DELTA_SUBTRACT (whole-chain delta audition), retired in ABI v55 (G17)
//   58  DYN_RESTORE (the dynamics restore's gain engine), retired in ABI v65 (E38 S20, Q33; the HPR engine, 59, replaces it)
inline constexpr uint32_t kRetiredStageKinds[] = {20u, 50u, 51u, 58u};
constexpr bool isRetiredStageKind(uint32_t kind) {
    for (uint32_t k : kRetiredStageKinds) {
        if (k == kind) return true;
    }
    return false;
}

struct StageRec {
    uint64_t laneMask;   // ABI v3 lane set (0 = laneA / laneFirst + laneCount)
    uint32_t kind;
    uint32_t id;
    uint32_t laneA;
    uint32_t laneB;
    uint32_t laneFirst;  // first output lane the stage runs on
    uint32_t laneCount;  // lanes it runs on (1, or all output lanes)
    uint32_t paramCount;
    uint32_t paramsOff;  // float[paramCount], live targets
    uint32_t stateOff;   // laneCount records of stateStride bytes
    uint32_t stateStride;
    uint32_t capacity;   // DELAY: capacity in frames
    uint32_t coefOff;    // PEQ: PeqSec[sections] (live and incoming biquad coefficients, crossfade counter)
    uint32_t sharedOff;  // ABI v3 stages: state shared by all of the stage's lanes
    float applied;       // last target the state acted on (GAIN, DELAY)
    uint32_t phase;      // E20 S5: 0 = runs on the calling thread; n > 0 = member of parallel phase n (consecutive stages with the same n)
    uint32_t carrySrc;   // ABI v20 (E9 S2): 1 + index of the stage in the outgoing snapshot a lazy FIR carry copies from (0 = none)
    uint32_t tailFrames; // ABI v53 (E23 S5a): frames after exact-zero input until the stage output is below 2^-24 (idle.hpp)
    uint32_t audibleTail;  // E23 S5e: the part of tailFrames the rest waits for; less than tailFrames only for the kinds
                           // whose control state settles in silence (idleSettles), which keep running until it has
    uint32_t tailDirty;  // E23 S5c: a live parameter changed since tailFrames was derived (idleRefreshTails recomputes only these)
    uint32_t shedOff;    // ABI v54 (E23 S7a): arena offset of the stage's ShedState (shed.hpp); 0 = the kind is not sheddable
    uint32_t preparedMask;  // PEQ, set at build: bit k = section k is type 9, bit 16 + k = type 10 (E33 G124)
};

// ABI v13. The host callback of the EXTERNAL stage, owned by the graph handle (snapshots hold a pointer to it).
struct ExternalSlot {
    std::atomic<n60_external_process_fn> fn{nullptr};
    std::atomic<n60_external_quiescent_fn> quiescent{nullptr};  // ABI v76: may the graph skip fn on a silent block?
    void *context = nullptr;      // written before fn is stored
    uint32_t channels = 0;
    float *delta = nullptr;       // channels * deltaStride floats: the processor's effect on the live block
    uint32_t deltaStride = 0;     // maxBlockFrames
    uint32_t deltaFrames = 0;     // realtime thread only: frames of valid delta this block (0 = none)
    std::atomic<uint64_t> calls{0};
    std::atomic<uint64_t> faults{0};
};

struct SnapHeader {
    uint32_t abiVersion;
    uint32_t epoch;
    double sampleRate;
    uint32_t maxBlockFrames;
    uint32_t inputChannels;
    uint32_t outputChannels;
    uint32_t stageCount;
    uint32_t stageTableOff;
    uint32_t rampFrames;  // 5 ms, clamped to 32..4096 frames
    uint32_t rawPad;      // bytes from the raw allocation to this header
    uint32_t parkFftSize;   // ABI v9: the kernel denoiser's view while it is off (0 = not tracked)
    uint32_t parkRevision;
    uint32_t parkCommand;
    uint32_t fadeFrames;  // rebuild crossfade length when this snapshot is adopted (0 = instant swap)
    uint32_t unlikeEpoch;      // E38 S27 part 4: newest epoch up to this one published with the equal-power law (0 = none)
    uint32_t delayCheckEpoch;  // same, with the "linear where the delays match" law; see fadesLinearly (graph.cpp)
    uint32_t historyEpoch;  // ABI v10: bumped (realtime thread) to drop the FIR input history; lanes compare it
    uint32_t follower;      // ABI v13: realtime thread only; 1 while this snapshot is the incoming side of a rebuild
    uint32_t firScheme;     // ABI v20: 0 uniform FIR engine, 1 non-uniform (N60_FIR_SCHEME_*)
    uint32_t parallelEnd;   // E20 S6b (G27): 1 + index of the last stage with phase != 0 (0 = none); set at build
    ExternalSlot *external; // ABI v13: the graph's EXTERNAL callback slot (set by the graph before publication)
    uint64_t *rtBudget;     // E9 S2: bytes of bulk clearing / copying left in this callback (the graph's; null = unlimited)
    uint32_t idleTailFrames; // ABI v53: graph tail (idle.hpp); recomputed on the realtime thread when a record is applied
    uint32_t idleSettleFrames;  // E23 S5e: exact-zero frames after which no control state still settles (>= idleTailFrames)
    float idleEntryPeak;     // ABI v53: output peak at or below which the graph may idle (2^-24, or the dither step)
    uint32_t shedScratchOff; // ABI v54 (E23 S7a): one block of input per lane for a shed stage in transition (shed.hpp); 0 = none
    const conv::TailHost *tailHost;  // E20 S6b: realtime thread only; set by runSnapshot while workers are on, else null
};

// PEQ parameters per section (type, Hz, dB, Q); the coefficient region holds one PeqSec per section.
constexpr uint32_t kPeqParamsPerSection = 4;

inline uint8_t *bytes(SnapHeader *h) { return reinterpret_cast<uint8_t *>(h); }
inline const uint8_t *bytes(const SnapHeader *h) { return reinterpret_cast<const uint8_t *>(h); }
inline StageRec *stages(SnapHeader *h) { return reinterpret_cast<StageRec *>(bytes(h) + h->stageTableOff); }
inline const StageRec *stages(const SnapHeader *h) {
    return reinterpret_cast<const StageRec *>(bytes(h) + h->stageTableOff);
}
inline float *paramsOf(SnapHeader *h, const StageRec &s) { return reinterpret_cast<float *>(bytes(h) + s.paramsOff); }
inline const float *paramsOf(const SnapHeader *h, const StageRec &s) {
    return reinterpret_cast<const float *>(bytes(h) + s.paramsOff);
}
inline uint8_t *laneState(SnapHeader *h, const StageRec &s, uint32_t laneIndex) {
    return bytes(h) + s.stateOff + size_t(laneIndex) * s.stateStride;
}
inline uint8_t *sharedState(SnapHeader *h, const StageRec &s) { return bytes(h) + s.sharedOff; }

// The k-th output lane of a stage.
inline uint32_t laneOf(const StageRec &r, uint32_t k) {
    if (r.laneMask == 0) return r.laneFirst + k;
    uint64_t m = r.laneMask;
    while (k-- != 0) m &= m - 1;
    return static_cast<uint32_t>(std::countr_zero(m));
}

// RBJ Audio EQ Cookbook biquad, normalised by a0 (b0 b1 b2 a1 a2), double precision.
bool designBiquad(uint32_t type, double rate, double f, double gainDb, double q, double out[5]) N60_RT_NONBLOCKING;
// E33 S26: a PEQ section type of 0..8 (cookbook) or 16..24 (matched, eqmatched.cpp; 21 and 22 are unused), double precision.
bool designEqSection(uint32_t type, double rate, double f, double gainDb, double q, double out[5]) N60_RT_NONBLOCKING;
double eqSectionMagnitude(const double c[5], double rate, double f) N60_RT_NONBLOCKING;

// Control thread. Validates the description (everything in n60_graph_desc) and builds
// the snapshot. Never touches live state.
n60_status buildSnapshot(const n60_graph_desc &desc, uint32_t epoch, SnapHeader **out);
n60_status validateDesc(const n60_graph_desc &desc);
// Any thread (E23 S6b): validateDesc plus the arena layout check of buildSnapshot, without building anything.
n60_status checkDesc(const n60_graph_desc &desc);
void freeSnapshot(SnapHeader *snap);

// Realtime thread. Runs the stages in place on `lanes` (outputChannels pointers).
// follower: the incoming side of a rebuild (see "External processor" in graph.h).
// jobs (E20 S5): when set and it has workers, phases of lane-independent stages run as one job per lane (jobs.hpp).
void runSnapshot(SnapHeader *snap, float *const *lanes, uint32_t frames,
                 std::atomic<uint64_t> &sanitisedSamples, bool follower = false, JobHost *jobs = nullptr) N60_RT_NONBLOCKING;

// E23 S5a. Realtime thread. The idle render: `lanes` hold exact zeros; runs only the keep-running stages (idle.hpp).
// `settling` (S5e): also moves on the stages whose control state is still settling (idleSettles). LOUDNESS and PROTECTION
// advance just that state (S5f, restLoudness and systemProtectionRest); the other kinds, and those two while a filter still
// rings, render in full with what they write zeroed. Returns how many stages rendered in full that way (a test counter).
uint32_t runSnapshotIdle(SnapHeader *snap, float *const *lanes, uint32_t frames,
                         std::atomic<uint64_t> &sanitisedSamples, bool settling, JobHost &jobs) N60_RT_NONBLOCKING;

// Control or realtime thread (pure). Checks one live parameter edit against the stage's
// kind and ranges: OK, BAD_ARGUMENT (index or value out of range) or UNSUPPORTED (the
// parameter needs a new topology). Reads only immutable snapshot fields.
n60_status validateParam(const SnapHeader *snap, const StageRec &stage, uint32_t paramIndex, float value);

// Realtime thread. Applies one mailbox record; false when it no longer fits. Sets
// *latencyMayChange when the applied parameter can change the reported latency.
bool applyParam(SnapHeader *snap, uint32_t stageId, uint32_t paramIndex, float value, bool *latencyMayChange) N60_RT_NONBLOCKING;
uint32_t snapshotLatency(const SnapHeader *snap) N60_RT_NONBLOCKING;
// Frames of latency each of the N60_GRAPH_MAX_CHANNELS lanes has accumulated before stage index `upTo`.
void snapshotLaneLatency(const SnapHeader *snap, uint32_t upTo, uint32_t *perLane) N60_RT_NONBLOCKING;
// ABI v57 (E31 S1): the frames one stage adds to each lane it writes (the one latency rule; see snapshot.cpp), and the
// n60_graph_describe_latency walk over a built snapshot (`kinds`: the described kind of each stage).
uint32_t stageAddedLatency(const SnapHeader *snap, const StageRec &r) N60_RT_NONBLOCKING;
void describeSnapshotLatency(const SnapHeader *snap, const uint32_t *kinds, n60_stage_latency *out, uint32_t *pathFrames,
                             n60_latency_report *report);

// Realtime thread (E9 S2c, closes G7; S2d, closes G9). The stages before index `i` of `to` are the same stages as in
// `from` (the caller has checked kind, id, lanes and parameters).
//
// upstreamStateCarriable: true when every stateful stage in [first, i) can be given the outgoing instance's running
// state, so a lazily carried FIR behind them sees the same input in both instances. Carried kinds: GAIN and
// OUTPUT_GAIN, PEQ (with its coefficient block), COMPRESSOR, CORE_DYNAMICS, EXPANDER, DYN_EQ, BASS_MGMT,
// STEREO_CROSSOVER, AMBIENT and CLEANUP (lanes plus shared block, copied whole; DELAY ranks after every FIR kind, so it is never upstream). Stateless kinds (sanitise,
// meters, M/S, analyser taps) need nothing. False for any other stateful kind (the denoiser included), for a stage
// whose bytes exceed `budget` together (`unbudgeted`: no limit), and for an upstream FIR unless firExact[j] says it was
// copied whole; the caller then does not run the FIR in lockstep and it warms in full. Pure: copies nothing.
bool upstreamStateCarriable(const SnapHeader *from, const SnapHeader *to, uint32_t i, uint64_t budget, bool unbudgeted,
                            uint32_t first, const uint8_t *firExact) N60_RT_NONBLOCKING;
// Copies that state (call only after upstreamStateCarriable). The bytes are deducted from `*budget` (saturating; null =
// unbudgeted). Stages before `first` are skipped (already copied for an earlier FIR). Returns the stages copied.
uint32_t carryUpstreamState(SnapHeader *from, SnapHeader *to, uint32_t i, uint64_t *budget, uint32_t first = 0) N60_RT_NONBLOCKING;

// Control thread (immutable fields only).
const StageRec *findStage(const SnapHeader *snap, uint32_t stageId);
// `live` (may be null or the same graph) is the one being heard: while another replaces it, its unread peaks and counts belong
// to the reading too, and it is read first, because readings only ever move from it to its successor.
bool readMeter(SnapHeader *live, SnapHeader *snap, uint32_t stageId, uint32_t lane, float *peak, float *rms);
// ABI v8 (E6 S8c). Control thread: over-range count of a meter stage lane (reset by the read), and the
// dynamics readback of a compressor, expander or protection stage lane (grMaxDb, peaks reset by the read).
bool readOverRange(SnapHeader *live, SnapHeader *snap, uint32_t stageId, uint32_t lane, uint64_t *count);
bool readDynamics(SnapHeader *live, SnapHeader *snap, uint32_t stageId, uint32_t lane, n60_dynamics_readback *out);
// ABI v44 (E33 S10). Control thread: monotonic input-over count of a METER_IN lane (paramCount 2; never reset by the read).
bool readInputOvers(SnapHeader *snap, uint32_t stageId, uint32_t lane, uint64_t *count);
// Realtime thread, at adopt: the totals continue across a rebuild. Returns the bytes copied.
uint64_t carryInputOvers(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING;

// Realtime thread (E38 S49 G192, S50 G196): readings across a rebuild. The level meters keep peaks and over-range samples since
// the last read, the protection stages their true peaks, deepest reductions and hard-limit events. While two graphs render, each
// such reading is kept in one place only, so a read, a cancel and the hand-over can neither repeat nor lose one:
//  - `beginReadings` (a rebuild starts): both graphs hold back what they measure, block by block;
//  - `commitReadings` (after both rendered a block): what was heard goes to the live graph's readings. While the new one only
//    warms up that is the live one's own; during the fade it is the larger peak and the larger of the two counts (both count the
//    same programme). A stage or lane that only one of them has keeps its own;
//  - `hearReadings` (the fade starts): with the same latency at that stage both counts start here. A later new graph still has to
//    play what the live one already counted; an earlier one is ahead by what the live one still has to play (HeldCount::miss);
//  - `foldReadings` (just before the outgoing graph retires, also without a fade): what is still unread moves to its successor;
//  - `settleReadings`: for as many frames as the two latencies differ, the graph that stays plays again what was already counted
//    in the other, so after each block only what goes beyond that is new;
//  - `releaseReadings`: the graph that stays measures for itself again.
// Same stage id, kind and lane only. Peaks are not settled: with different latencies a peak that both play is read again when it
// is heard again, which a peak-hold meter does not show. Limit of the counts: with different latencies a new graph that also
// sounds different (louder) can bring in what it counted in its unheard warm-up, and one that goes over at other moments than the
// live one can have some of that taken for the same event. And after two changes of the latency in quick succession (12, 30, 12 ms),
// with clipping bursts 4 to 29 ms apart, the counts can be up to one burst too low. All only while the graphs change over.
// `beginReadings` returns the largest latency difference at such a stage, in frames; `played` counts the frames of the rebuild,
// with the block just rendered of `frames`.
// All bounded, no allocation, no lock, sound untouched, any rate and channel count, no latency; the control thread may read either
// graph meanwhile. A new snapshot starts with nothing held. `foldReadings` returns the bytes moved.
uint32_t beginReadings(SnapHeader *live, SnapHeader *next) N60_RT_NONBLOCKING;
void commitReadings(SnapHeader *live, SnapHeader *next, bool nextHeard, uint64_t played, uint32_t frames) N60_RT_NONBLOCKING;
void hearReadings(SnapHeader *live, SnapHeader *next) N60_RT_NONBLOCKING;
void settleReadings(SnapHeader *h) N60_RT_NONBLOCKING;
void releaseReadings(SnapHeader *h) N60_RT_NONBLOCKING;
uint64_t foldReadings(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING;

// Realtime thread. One event count of a stage across a rebuild: everything counted, where that stood when the rebuild began, and
// how much since then has been handed to the readers. `given` is ahead of `since()` while the graph still has to play what was counted
// in the other one; a new rebuild keeps that much.
struct HeldCount {
    uint64_t all, base, given;
    uint64_t missed;  // new graph: what the live one counted from before this one began, part of since()
    uint64_t opening; // new graph: what it counted in its first block
    int64_t lead;     // new graph: how many frames it is ahead of the live one (negative: behind)
    uint64_t since() const { return all - base + missed; }
    void clear() { *this = HeldCount{all, all, 0, 0, 0, 0}; }
    void begin() {
        given -= std::min(given, since());
        base = all;
        missed = opening = 0;
        lead = 0;
    }
    // The new graph's count begins, `ahead` frames ahead of `live`, which has begun: it never plays what `live` still has to replay.
    void begin(const HeldCount &live, int64_t ahead) {
        *this = HeldCount{all, all, ahead > 0 ? live.given : 0, 0, 0, ahead};
    }
    // Nor what `live` plays in the first `lead` frames; the rest of the block in which those end is what this one played first.
    // `played` frames so far, `frames` of them in the block just rendered. Being ahead, its count is never below the live one's:
    // what is lacking later it could not play either (its own delay lines were empty).
    void miss(const HeldCount &live, uint64_t played, uint32_t frames) {
        if (lead <= 0) return;
        if (played == frames) opening = since();
        const uint64_t was = live.since();
        if (played < static_cast<uint64_t>(lead) + frames) {
            const uint64_t both = played > static_cast<uint64_t>(lead) ? opening : 0;
            if (was > both) missed = std::max(missed, was - both);
        }
        if (was > since()) missed += was - since();
    }
    // What is new since the last call, of this count and (when the other graph is heard too) the other's.
    uint64_t take(const HeldCount *other) {
        const uint64_t total = other != nullptr ? std::max(since(), other->since()) : since();
        const uint64_t fresh = total > given ? total - given : 0;
        given += fresh;
        return fresh;
    }
    void hear(HeldCount &live) {
        if (lead > 0) return;
        if (lead == 0) live.begin();
        base = all - std::min(since(), live.since());
    }
    // `was` retires and this count goes on.
    void follow(const HeldCount &was) { given = was.given; }
};

// Non-negative floats order like their bit patterns, so a peak-hold is an atomic max on the bits. The realtime
// thread raises it; the control thread resets it with exchange(0). Wait-free on the realtime side apart from
// the (bounded, lock-free) compare-exchange retry against the one reader.
inline uint32_t floatToBits(float v) {
    uint32_t b;
    std::memcpy(&b, &v, sizeof b);
    return b;
}
inline float bitsToFloat(uint32_t b) {
    float v;
    std::memcpy(&v, &b, sizeof v);
    return v;
}
inline void atomicMaxFloat(std::atomic<uint32_t> &a, float v) {
    const uint32_t nb = floatToBits(v);
    uint32_t seen = a.load(std::memory_order_relaxed);
    while (nb > seen && !a.compare_exchange_weak(seen, nb, std::memory_order_relaxed)) {
    }
}

// E33 G125, G126: a changed Linkwitz design (a prepared PEQ pair, or a way's own transform) starts from zero state and
// runs unheard on the programme until its start-up error has decayed by e^-6 (under 2 % even for a double pole), then
// crossfades. The time constant is that of its slowest pole. Bounded to one second, so a very high target Q at a very low
// corner cannot hold edits back for longer. c is {b0, b1, b2, a1, a2}.
inline uint32_t peqWarmFrames(const double *c, double rate) N60_RT_NONBLOCKING {
    const double a1 = c[3], a2 = c[4], disc = a1 * a1 - 4.0 * a2;
    const double radius = disc < 0.0 ? std::sqrt(a2) : 0.5 * (std::fabs(a1) + std::sqrt(disc));
    if (!(radius > 0.0)) return 0;
    if (!(radius < 1.0)) return static_cast<uint32_t>(rate);
    return static_cast<uint32_t>(std::min(-6.0 / std::log(radius), rate));
}

}  // namespace n60

#endif
