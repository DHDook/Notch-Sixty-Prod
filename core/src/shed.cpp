// E23 S7a (graph ABI v54): overload shed. See shed.hpp for the realtime documentation and n60/graph.h for the contract.
#include "shed.hpp"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstring>
#include <new>

#include "stages_dsp.hpp"
#include "stages_multiband.hpp"
#include "xtc/stage.hpp"

namespace n60 {
namespace {

constexpr size_t kAlign = 64;
size_t up(size_t v) { return (v + (kAlign - 1)) & ~(kAlign - 1); }
constexpr double kFadeSeconds = 0.010;
// MULTIBAND parameter block (stages_multiband.cpp): the look-ahead is [42] in blocks of 43 values or more (ABI v37).
constexpr uint32_t kMbLookahead = 42, kMbLookaheadBlock = 43;

bool observerKind(uint32_t kind) {
    return kind == N60_STAGE_ANALYSER_TAP_EQ || kind == N60_STAGE_ANALYSER_TAP_DYN || kind == N60_STAGE_METER_OUT;
}
bool pairKind(uint32_t kind) {
    return kind == N60_STAGE_IMAGE || kind == N60_STAGE_DEESS || kind == N60_STAGE_MULTIBAND || kind == N60_STAGE_CROSSFEED ||
           kind == N60_STAGE_CROSSTALK;
}

// Lanes the stage changes: a pair for the pair kinds, the lane set for the denoiser, none for observers.
uint32_t shedLanes(const n60_stage_desc &s, uint32_t outCh) {
    if (observerKind(s.kind)) return 0;
    if (pairKind(s.kind)) return 2;
    if (s.laneMask != 0) return static_cast<uint32_t>(std::popcount(s.laneMask));
    return s.laneA == N60_LANE_ALL ? outCh : 1u;
}

// The stage's latency from its description (validated already); shedInit checks it against the stage's own latency.
uint32_t ringFromDesc(const n60_stage_desc &s) {
    if (s.kind == N60_STAGE_DENOISER && s.paramCount > 1) return 1024u << static_cast<uint32_t>(s.params[1]);
    if (s.kind == N60_STAGE_MULTIBAND && s.paramCount >= kMbLookaheadBlock) return static_cast<uint32_t>(s.params[kMbLookahead]);
    if (s.kind == N60_STAGE_CROSSTALK && s.paramCount >= xtc::kFixedParams) return xtc::latency(s.params);  // E35 S2
    return 0;
}

uint32_t stageLatency(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    if (r.kind == N60_STAGE_DENOISER) return dspLatency(h, r);
    if (r.kind == N60_STAGE_MULTIBAND) return multibandLatency(h, r);
    if (r.kind == N60_STAGE_CROSSTALK) return xtc::latency(paramsOf(h, r));
    return 0;
}

float *ringOf(SnapHeader *h, const ShedState &S, uint32_t k) N60_RT_NONBLOCKING {
    return reinterpret_cast<float *>(bytes(h) + S.ringOff) + static_cast<size_t>(k) * S.ringLen;
}
float *scratchOf(SnapHeader *h, uint32_t k) N60_RT_NONBLOCKING {
    return reinterpret_cast<float *>(bytes(h) + h->shedScratchOff) + static_cast<size_t>(k) * h->maxBlockFrames;
}

uint32_t mirrorOf(uint32_t phase) N60_RT_NONBLOCKING {
    switch (phase) {
        case kShedWarm:
        case kShedFade: return N60_SHED_SHEDDING;
        case kShedShed: return N60_SHED_SHED;
        case kShedRestoreWarm:
        case kShedRestoreFade: return N60_SHED_RESTORING;
        default: return N60_SHED_RUNNING;
    }
}

void setPhase(ShedState &S, uint32_t phase, uint32_t pos) N60_RT_NONBLOCKING {
    S.phase = phase;
    S.pos = pos;
    S.mirror.store(mirrorOf(phase), std::memory_order_relaxed);
}

// x[i] := ring delayed by ringLen (in place); the ring keeps the newest ringLen input samples. Exact (a copy, no arithmetic).
void delayLane(float *ring, uint32_t len, uint32_t pos, float *x, uint32_t n) N60_RT_NONBLOCKING {
    uint32_t i = 0;
    while (i < n) {
        const uint32_t c = std::min(n - i, len - pos);
        std::swap_ranges(x + i, x + i + c, ring + pos);
        i += c;
        pos += c;
        if (pos == len) pos = 0;
    }
}

// Runs every lane's ring over the given buffers (the stage lanes, or the saved input) and advances the shared position.
void delayAll(SnapHeader *h, ShedState &S, float *const *lanes, bool scratch, uint32_t frames) N60_RT_NONBLOCKING {
    if (S.ringLen == 0) return;
    for (uint32_t k = 0; k < S.laneCount; ++k) {
        float *x = scratch ? scratchOf(h, k) : lanes[S.lane[k]];
        delayLane(ringOf(h, S, k), S.ringLen, S.ringPos, x, frames);
    }
    if (S.ringCarryLeft != 0) S.ringWrote = static_cast<uint32_t>(std::min<uint64_t>(S.ringLen, static_cast<uint64_t>(S.ringWrote) + frames));
    S.ringPos = static_cast<uint32_t>((static_cast<uint64_t>(S.ringPos) + frames) % S.ringLen);
}

constexpr uint64_t kMinResetChunk = kShedMinChunk;  // bytes of restore copy per callback even when the allowance is spent (progress)

n60_denoiser_state *holdOf(SnapHeader *h, const ShedState &S) N60_RT_NONBLOCKING {
    return S.holdOff != 0 ? reinterpret_cast<n60_denoiser_state *>(bytes(h) + S.holdOff) : nullptr;
}

void charge(SnapHeader *h, uint64_t bytesCopied) N60_RT_NONBLOCKING {
    if (h->rtBudget != nullptr) *h->rtBudget -= std::min(*h->rtBudget, bytesCopied);
}

// Starts a return to the state at build: saves the denoiser profile (unless an unfinished reset already holds it). The copy
// itself is resetStep's.
void resetBegin(SnapHeader *h, const StageRec &r, ShedState &S) N60_RT_NONBLOCKING {
    if (S.pristineOff == 0) return;
    n60_denoiser_state *hold = holdOf(h, S);
    if (hold != nullptr && S.holdValid == 0 && dspDenoiserExportStage(h, r, hold)) {
        S.holdValid = 1;
        charge(h, sizeof(n60_denoiser_state));
    }
    S.resetLeft = S.stateBytes;
}

// Copies up to `allowance` bytes (at least kMinResetChunk) of the state at build; puts the profile back when done. True when
// the stage is back at its state at build. Returns the bytes copied through *copied.
bool resetStep(SnapHeader *h, const StageRec &r, ShedState &S, uint64_t allowance, uint64_t *copied) N60_RT_NONBLOCKING {
    const uint64_t chunk = std::min<uint64_t>(S.resetLeft, std::max(allowance, kMinResetChunk));
    const uint32_t at = S.stateBytes - S.resetLeft;
    std::memcpy(bytes(h) + S.stateBegin + at, bytes(h) + S.pristineOff + at, static_cast<size_t>(chunk));
    S.resetLeft -= static_cast<uint32_t>(chunk);
    *copied = chunk;
    if (S.resetLeft != 0) return false;
    n60_denoiser_state *hold = holdOf(h, S);
    if (hold != nullptr && S.holdValid != 0) {
        dspDenoiserImportStage(h, r, hold);
        S.holdValid = 0;
        *copied += sizeof(n60_denoiser_state);
    }
    return true;
}

// A denoiser whose restore copy has started (it may have overwritten part of the live profile) gets its held profile back,
// and its live state counts as whole again (resetLeft = stateBytes: a later restore copies from the start). The hold stays
// valid, as the live profile equals it, so the next restore needs no new export. At most one import per copy step, so a
// flood of shed/restore records costs one export and one import per stage per callback (G68). Returns the bytes copied.
uint64_t putHeldBack(SnapHeader *h, const StageRec &r, ShedState &S) N60_RT_NONBLOCKING {
    n60_denoiser_state *hold = holdOf(h, S);
    if (hold == nullptr || S.holdValid == 0 || S.resetLeft >= S.stateBytes) return 0;
    dspDenoiserImportStage(h, r, hold);
    S.resetLeft = S.stateBytes;
    return sizeof(n60_denoiser_state);
}

}  // namespace

bool shedKindSheddable(uint32_t kind) N60_RT_NONBLOCKING {
    switch (kind) {
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN:
        case N60_STAGE_METER_OUT:
        case N60_STAGE_DENOISER:
        case N60_STAGE_MULTIBAND:
        case N60_STAGE_DEESS:
        case N60_STAGE_IMAGE:
        case N60_STAGE_CROSSTALK:
        case N60_STAGE_CROSSFEED: return true;
        default: return false;
    }
}

size_t shedRegionBytes(const n60_stage_desc &s, uint32_t outCh, size_t stateBytes) {
    if (!shedKindSheddable(s.kind)) return 0;
    size_t total = up(sizeof(ShedState));
    if (observerKind(s.kind)) return total;
    total += up(sizeof(float) * static_cast<size_t>(shedLanes(s, outCh)) * ringFromDesc(s));
    total += up(stateBytes);
    if (s.kind == N60_STAGE_DENOISER) total += up(sizeof(n60_denoiser_state));
    return total;
}

size_t shedScratchBytes(const n60_stage_desc &s, uint32_t outCh, uint32_t maxBlockFrames) {
    if (!shedKindSheddable(s.kind) || observerKind(s.kind)) return 0;
    return up(sizeof(float) * static_cast<size_t>(shedLanes(s, outCh)) * maxBlockFrames);
}

bool shedInit(SnapHeader *h, StageRec &r, uint32_t off, uint32_t descKind, uint32_t flags, uint32_t stateBegin, uint32_t stateBytes) {
    r.shedOff = off;
    ShedState &S = *new (bytes(h) + off) ShedState{};
    S.kind = r.kind;
    S.passive = observerKind(descKind) ? 1u : 0u;
    S.fadeFrames = std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(kFadeSeconds * h->sampleRate)));
    uint32_t next = off + static_cast<uint32_t>(up(sizeof(ShedState)));
    if (S.passive == 0) {
        if (pairKind(descKind)) {
            S.laneCount = 2;
            S.lane[0] = static_cast<uint8_t>(r.laneA);
            S.lane[1] = static_cast<uint8_t>(r.laneB);
        } else {
            S.laneCount = r.laneCount;
            for (uint32_t k = 0; k < r.laneCount; ++k) S.lane[k] = static_cast<uint8_t>(laneOf(r, k));
        }
        // The planned ring came from the description; it must be the stage's own latency.
        n60_stage_desc planned{};
        planned.kind = descKind;
        planned.paramCount = r.paramCount;
        planned.params = paramsOf(h, r);
        S.ringLen = ringFromDesc(planned);
        if (S.ringLen != stageLatency(h, r)) return false;
        S.ringOff = next;
        next += static_cast<uint32_t>(up(sizeof(float) * static_cast<size_t>(S.laneCount) * S.ringLen));
        S.stateBegin = stateBegin;
        S.stateBytes = stateBytes;
        S.pristineOff = next;
        std::memcpy(bytes(h) + next, bytes(h) + stateBegin, stateBytes);
        next += static_cast<uint32_t>(up(stateBytes));
        if (descKind == N60_STAGE_DENOISER) S.holdOff = next;
    }
    S.target = (flags & N60_STAGE_FLAG_SHED) != 0 ? 1u : 0u;
    setPhase(S, S.target != 0 ? kShedShed : kShedRunning, 0);
    return true;
}

n60_status shedValidate(const StageRec &r, float value) N60_RT_NONBLOCKING {
    return (r.shedOff != 0 && (value == 0.0f || value == 1.0f)) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
}

void shedApply(SnapHeader *h, StageRec &r, bool shed) N60_RT_NONBLOCKING {
    if (r.shedOff == 0) return;
    ShedState &S = *shedOf(h, r);
    S.target = shed ? 1u : 0u;
    if (S.passive != 0) {  // observers: on or off, nothing to fade
        setPhase(S, shed ? kShedShed : kShedRunning, 0);
        return;
    }
    const uint32_t mirrorPos = S.fadeFrames - std::min(S.pos, S.fadeFrames);  // the same mix point, seen from the other side
    switch (S.phase) {
        case kShedRunning:
            if (shed) setPhase(S, S.ringLen != 0 ? kShedWarm : kShedFade, 0);
            break;
        case kShedWarm:  // still heard as running
            if (!shed) setPhase(S, kShedRunning, 0);
            break;
        case kShedFade:
            if (!shed) setPhase(S, kShedRestoreFade, mirrorPos);
            break;
        case kShedShed:
            if (!shed) {  // the copy back to the state at build runs over the next callbacks (shedBefore); heard: delayed input
                resetBegin(h, r, S);
                setPhase(S, kShedRestoreWarm, 0);
            }
            break;
        case kShedRestoreWarm:  // still heard as shed; an unfinished copy restarts from the start at the next restore
            if (shed) {
                charge(h, putHeldBack(h, r, S));  // the frozen state keeps the learned profile (a republish or park reads it)
                setPhase(S, kShedShed, 0);
            }
            break;
        case kShedRestoreFade:
            if (shed) setPhase(S, kShedFade, mirrorPos);
            break;
        default: break;
    }
}

bool shedBefore(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING {
    ShedState &S = *shedOf(h, r);
    if (S.phase == kShedShed) return false;
    if (S.passive != 0) return true;
    const size_t n = sizeof(float) * frames;
    for (uint32_t k = 0; k < S.laneCount; ++k) std::memcpy(scratchOf(h, k), lanes[S.lane[k]], n);
    S.ran = 1;
    if (S.phase == kShedRestoreWarm && S.resetLeft != 0) {  // the stage runs only once it is back at its state at build
        uint64_t copied = 0;
        const bool done = resetStep(h, r, S, h->rtBudget != nullptr ? *h->rtBudget : S.resetLeft, &copied);
        charge(h, copied);
        S.ran = done ? 1u : 0u;  // the copy finished before the stage runs, so it may run this block
    }
    return S.ran != 0;
}

void shedAfter(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING {
    ShedState &S = *shedOf(h, r);
    if (S.passive != 0) return;
    if (S.phase == kShedShed) {
        delayAll(h, S, lanes, false, frames);
        S.holdValid = 0;  // a frozen stage's live profile equals the hold; the next restore exports again (once per callback)
        return;
    }
    delayAll(h, S, lanes, true, frames);  // the saved input becomes the delayed input; the ring is fed
    const uint32_t F = S.fadeFrames;
    switch (S.phase) {
        case kShedWarm:
            S.pos += frames;
            if (S.pos >= S.ringLen) setPhase(S, kShedFade, 0);
            return;
        case kShedRestoreWarm:
            for (uint32_t k = 0; k < S.laneCount; ++k) std::memcpy(lanes[S.lane[k]], scratchOf(h, k), sizeof(float) * frames);
            if (S.ran != 0) {  // the stage ran this block from its state at build: its silent warm advances
                S.pos += frames;
                if (S.pos >= S.ringLen) setPhase(S, kShedRestoreFade, 0);
            }
            return;
        case kShedFade:
        case kShedRestoreFade: {
            // Linear law: heard = from * (1 - t) + to * t, t = (pos + i) / F. Going down `to` is the delayed input; coming back it
            // is the stage output. Past the fade only `to` is heard.
            const bool down = S.phase == kShedFade;
            const uint32_t pos = S.pos;
            const uint32_t active = pos >= F ? 0u : std::min(frames, F - pos);
            const double inv = 1.0 / static_cast<double>(F);
            for (uint32_t k = 0; k < S.laneCount; ++k) {
                float *y = lanes[S.lane[k]];
                const float *d = scratchOf(h, k);
                const float *a = down ? y : d;  // from (each a[i] and b[i] is read before y[i] is written)
                const float *b = down ? d : y;  // to
                for (uint32_t i = 0; i < active; ++i) {
                    const double t = static_cast<double>(pos + i) * inv;
                    y[i] = static_cast<float>(static_cast<double>(a[i]) * (1.0 - t) + static_cast<double>(b[i]) * t);
                }
                if (down && active < frames) std::memcpy(y + active, d + active, sizeof(float) * (frames - active));
            }
            S.pos = pos + frames;
            if (S.pos >= F) setPhase(S, down ? kShedShed : kShedRunning, 0);
            return;
        }
        default: return;
    }
}

void shedSettleHeld(SnapHeader *h) N60_RT_NONBLOCKING {
    StageRec *table = stages(h);
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        if (table[i].shedOff == 0 || table[i].kind != N60_STAGE_DENOISER) continue;
        ShedState &S = *shedOf(h, table[i]);
        if (S.phase == kShedRestoreWarm) charge(h, putHeldBack(h, table[i], S));
    }
}

namespace {

// `Y` (of `to`) takes its twin `X`'s shed state, then its target (the build flag, or the last record applied to it) as a
// record would be. It may run twice on one snapshot (a deferred fade-less swap carries again), so it reads the target from
// Y.target, never from the phase.
uint64_t inheritShed(const ShedState &X, SnapHeader *to, StageRec &y, ShedState &Y, bool planRing) N60_RT_NONBLOCKING {
    const bool shed = Y.target != 0;
    const bool ringOk = X.ringLen == Y.ringLen && X.laneCount == Y.laneCount && std::memcmp(X.lane, Y.lane, Y.laneCount) == 0;
    uint64_t copied = putHeldBack(to, y, Y);  // a second carry: Y's own profile is whole before its phase is replaced (a fresh Y has holdValid 0: no-op)
    Y.holdValid = 0;
    Y.resetLeft = 0;
    // The ring is heard once the twin is fading, shed or restoring. A warming twin's ring is not heard yet: Y restarts the
    // warm and fills its own (no copy). Without a usable ring a shed or fading twin is heard from Y's ring (silent when new:
    // the bound in shed.hpp).
    const bool heard = X.phase != kShedRunning && X.phase != kShedWarm;
    // Planned again by a second carry (the deferred swap): a shed stage downstream of a lazily carried FIR wrote its ring from
    // the not-yet-warm FIR output meanwhile, and the swap waits for this copy too (graph.cpp).
    // G123: a second carry plans it only when the caller says the incoming rings are not trustworthy (a lazily carried FIR was
    // not warm); otherwise the ring is the incoming's own plus what the first plan still has to copy, and what the incoming
    // wrote since the adopt (from an input that may differ upstream) is kept.
    // A stage that became heard since the first carry (a record posted meanwhile) and was never planned is planned now.
    const bool plan = planRing || Y.ringSrcOff == 0;
    if (plan) Y.ringCarryLeft = 0;
    if (plan && ringOk && Y.ringLen != 0 && heard) {
        Y.ringSrcOff = X.ringOff;
        Y.ringCarryLeft = static_cast<uint32_t>(sizeof(float) * static_cast<size_t>(Y.laneCount) * Y.ringLen);
        Y.ringPos = X.ringPos;
        Y.ringPlanPos = X.ringPos;
        Y.ringWrote = 0;
    }
    const uint32_t pos = X.phase == kShedWarm ? 0u : X.pos;
    Y.ran = 0;
    setPhase(Y, X.phase, pos);
    if (X.phase == kShedRestoreWarm && !shed) {
        // The other carries copied the twin's half-reset (or warming) state: start the copy and the warm again. With a shed
        // target the record below goes straight back to shed instead (putting a held profile back).
        resetBegin(to, y, Y);
        Y.pos = 0;
    }
    shedApply(to, y, shed);
    return copied;
}

}  // namespace

uint64_t shedCarry(SnapHeader *from, SnapHeader *to, bool planRings) N60_RT_NONBLOCKING {
    uint64_t copied = 0;
    StageRec *table = stages(to);
    StageRec *src = stages(from);
    const uint32_t srcCount = from->stageCount;
    // Each search starts after the last match: linear in the stage count when a republish keeps the stage order (the usual
    // case); a reordered table falls back to a full scan per stage (quadratic id compares over a bounded table, no copies).
    uint32_t cursor = 0;
    for (uint32_t i = 0; i < to->stageCount; ++i) {
        StageRec &y = table[i];
        if (y.shedOff == 0) continue;
        ShedState &Y = *shedOf(to, y);
        if (Y.passive != 0) continue;
        StageRec *x = nullptr;
        for (uint32_t n = 0; n < srcCount; ++n) {
            const uint32_t j = cursor + n < srcCount ? cursor + n : cursor + n - srcCount;
            if (src[j].id == y.id) {
                x = &src[j];
                cursor = j + 1 < srcCount ? j + 1 : 0u;
                break;
            }
        }
        if (x == nullptr || x->shedOff == 0 || x->kind != y.kind) continue;
        const ShedState &X = *shedOf(from, *x);
        if (X.passive != 0) continue;
        copied += inheritShed(X, to, y, Y, planRings);
    }
    return copied;
}

namespace {
// G123: copies bytes [at, at + n) of the planned ring (lane-major) from the outgoing snapshot, leaving the slots the incoming
// stage has written since the plan (an arc of `wrote` slots from ringPlanPos) as they are.
void copyUnwritten(SnapHeader *from, SnapHeader *to, const ShedState &Y, uint32_t at, uint32_t n) N60_RT_NONBLOCKING {
    const uint32_t len = Y.ringLen;
    const uint32_t first = at / sizeof(float);
    const uint32_t last = first + n / sizeof(float);
    // The written arc as up to two linear intervals of slots.
    const uint64_t end = static_cast<uint64_t>(Y.ringPlanPos) + Y.ringWrote;
    const uint32_t w[2][2] = {{Y.ringPlanPos, static_cast<uint32_t>(std::min<uint64_t>(len, end))},
                              {0, end > len ? static_cast<uint32_t>(end - len) : 0u}};
    for (uint32_t lane = first / len; lane * static_cast<uint64_t>(len) < last; ++lane) {
        const uint32_t base = lane * len;
        const uint32_t a = std::max(first, base) - base;
        const uint32_t b = static_cast<uint32_t>(std::min<uint64_t>(last, static_cast<uint64_t>(base) + len) - base);
        // Subtract the (at most two) written intervals from [a, b).
        uint32_t piece[4][2] = {{a, b}, {0, 0}, {0, 0}};
        uint32_t count = 1;
        for (const auto &iv : w) {
            if (iv[0] >= iv[1]) continue;
            uint32_t next[4][2];
            uint32_t m = 0;
            for (uint32_t i = 0; i < count; ++i) {
                const uint32_t lo = piece[i][0], hi = piece[i][1];
                if (iv[1] <= lo || iv[0] >= hi) {
                    next[m][0] = lo;
                    next[m++][1] = hi;
                    continue;
                }
                if (iv[0] > lo) {
                    next[m][0] = lo;
                    next[m++][1] = iv[0];
                }
                if (iv[1] < hi) {
                    next[m][0] = iv[1];
                    next[m++][1] = hi;
                }
            }
            for (uint32_t i = 0; i < m; ++i) {
                piece[i][0] = next[i][0];
                piece[i][1] = next[i][1];
            }
            count = m;
        }
        for (uint32_t i = 0; i < count; ++i) {
            const size_t off = (static_cast<size_t>(base) + piece[i][0]) * sizeof(float);
            std::memcpy(bytes(to) + Y.ringOff + off, bytes(from) + Y.ringSrcOff + off, (piece[i][1] - piece[i][0]) * sizeof(float));
        }
    }
}
}  // namespace

uint64_t shedRingStep(SnapHeader *from, SnapHeader *to, uint64_t allowance, bool *pending) N60_RT_NONBLOCKING {
    uint64_t copied = 0;
    *pending = false;
    StageRec *table = stages(to);
    for (uint32_t i = 0; i < to->stageCount; ++i) {
        if (table[i].shedOff == 0) continue;
        ShedState &Y = *shedOf(to, table[i]);
        if (Y.ringCarryLeft == 0) continue;
        const uint64_t room = allowance - copied;
        const uint32_t total = static_cast<uint32_t>(sizeof(float) * static_cast<size_t>(Y.laneCount) * Y.ringLen);
        // Whole floats only; the cursor runs lane by lane (a lane is ringLen floats).
        const uint32_t n = static_cast<uint32_t>(std::min<uint64_t>(Y.ringCarryLeft, room) & ~uint64_t{3});
        if (n != 0) {
            copyUnwritten(from, to, Y, total - Y.ringCarryLeft, n);
            Y.ringCarryLeft -= n;
            copied += n;
        }
        if (Y.ringCarryLeft != 0) *pending = true;
    }
    return copied;
}

uint32_t shedIdleTail(const SnapHeader *h, const StageRec &r, uint32_t plainTail) N60_RT_NONBLOCKING {
    if (r.shedOff == 0) return plainTail;
    const ShedState &S = *shedOf(h, r);
    switch (S.phase) {
        case kShedRunning: return plainTail;
        case kShedShed: return S.passive != 0 ? plainTail : S.ringLen;
        default: {
            const uint64_t t = static_cast<uint64_t>(plainTail) + S.ringLen + S.fadeFrames;
            return t > 0xffffffffull ? 0xffffffffu : static_cast<uint32_t>(t);
        }
    }
}

bool shedRead(SnapHeader *h, uint32_t stageId, uint32_t *state) {
    const StageRec *r = findStage(h, stageId);
    if (r == nullptr || r->shedOff == 0) return false;
    *state = shedOf(h, *r)->mirror.load(std::memory_order_relaxed);
    return true;
}

}  // namespace n60
