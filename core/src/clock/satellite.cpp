// E37 S2: one satellite output's path (two DLLs, follower, resampler) and the ring sizing rule. See n60/clock.h.
//
// E37 S4a, anchored delay (N60_CLOCK_SATELLITE_ANCHORED). The master publishes, per push, the ring's write index before
// the block and the block's host time through a sequence lock (three relaxed atomics fenced by a sequence counter; the
// satellite retries nothing and simply skips the anchor for one callback when it sees a write in progress). The
// satellite turns its own block's host time into the graph frame the master presents at that moment
// (wv = W0 + (t - t0) x master rate / 2^halvings, lane frames) and asks for the read head `delayLane` frames behind it. The
// same host-time fill (wv minus the head) feeds the follower's trim, shifted so the follower still sees its configured
// target, so the trim holds the anchored delay instead of the ring fill's sawtooth mean.
//
// Realtime (AGENTS.md section 4). Allocation: create only (nothrow). Synchronisation: push belongs to the master thread,
// render to the satellite thread; they meet only in the resampler ring (single-producer single-consumer atomics) and the
// master DLL's published rate. The control plane reaches the satellite thread through two relaxed atomic flags (relock,
// mute). Latency: n60_satellite_latency_frames. Rates: any, 44.1 to 384 kHz, equal or not. Channels: 1 to
// N60_CLOCK_MAX_CHANNELS. Reset: relock is the only reset (satellite side, behind a fade); the master side never resets.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstddef>
#include <cstring>
#include <limits>
#include <new>

#include "n60/clock.h"
#include "resampler_internal.hpp"

static_assert(std::atomic<double>::is_always_lock_free && std::atomic<uint64_t>::is_always_lock_free &&
                  std::atomic<uint32_t>::is_always_lock_free,
              "the anchor's sequence lock must be lock-free");

namespace {
// Anchored mode: consecutive satellite callbacks with no usable anchor (no valid host time on either side, or a master
// that has not pushed twice) after which the v3 prime is allowed, so a device that never delivers host times still plays.
// A read that meets the master mid-update lasts one callback, far below this.
constexpr uint32_t kAnchorFallbackBlocks = 256;
inline bool finitePositive(double v) { return std::isfinite(v) && v > 0.0; }

uint32_t ceilDiv(double num, double den) { return static_cast<uint32_t>(std::ceil(num / den)); }
}  // namespace

struct n60_satellite {
    n60_satellite_config cfg{};
    n60_clock_dll *masterDll = nullptr;
    n60_clock_dll *satDll = nullptr;
    n60_clock_follower *follower = nullptr;
    n60_clock_resampler *resampler = nullptr;
    uint32_t lanes = 1;
    double latency = 0.0;
    uint32_t targetFrames = 0;
    // Satellite-thread state.
    double lastHost = 0.0;
    bool haveHost = false;
    uint64_t seenLoss = 0, seenLockCount = 0;
    uint64_t relocks = 0;
    // Control plane to satellite thread.
    std::atomic<bool> relockRequest{false};
    std::atomic<uint32_t> muted{0};
    // Published copy (relaxed, per field).
    std::atomic<uint32_t> pState{0}, pPrimed{0};
    std::atomic<double> pRatio{0.0}, pMeasured{0.0}, pFill{0.0}, pMasterRate{0.0}, pSatRate{0.0};
    std::atomic<uint64_t> masterInvalid{0};  // master thread
    uint64_t satInvalid = 0;                 // satellite thread
    std::atomic<uint64_t> pInvalid{0}, pFillFrames{0};
    std::atomic<uint64_t> pLock{0}, pLoss{0}, pOver{0}, pUnder{0}, pDropped{0}, pStarved{0}, pRelock{0};
    // E37 S4a anchored delay. Master thread writes the anchor (sequence lock); satellite thread reads it.
    bool anchored = false;
    double delayLane = 0.0;  // lane frames between the anchor's virtual write index and the read head
    uint32_t anchorMisses = 0;  // satellite thread: consecutive callbacks with no usable anchor
    std::atomic<uint32_t> anchorSeq{0};
    std::atomic<uint64_t> anchorWrite{0};
    std::atomic<double> anchorHost{0.0};
    // E39 S6a stamp windows. Leader array: master thread. Member array: satellite thread. Preallocated at create.
    n60_clock_stamp *leaderStamps = nullptr;
    n60_clock_stamp *memberStamps = nullptr;
    uint32_t stampDecimation[2] = {1, 1};   // blocks per stamp, fixed at create from the rate and buffer (leader, member)
    double stampShiftFrames = 0.0;          // member stamp frame = read head x halvings divisor minus this (half-band delays)
    std::atomic<uint32_t> stampArm{0};      // generation: odd while armed; each arm call increments it
    std::atomic<uint32_t> leaderCount{0}, memberCount{0};
    uint32_t leaderGen = 0, memberGen = 0, leaderSkip = 0, memberSkip = 0;  // owner-thread copies
};

extern "C" {

uint32_t n60_clock_ring_sizing(double masterRate, double satelliteRate, uint32_t masterBufferFrames,
                               uint32_t satelliteBufferFrames, uint32_t halvings, uint32_t taps, uint32_t *capacity,
                               uint32_t *target) {
    if (!finitePositive(masterRate) || !finitePositive(satelliteRate) || masterBufferFrames == 0 ||
        satelliteBufferFrames == 0 || halvings > 4 || capacity == nullptr || target == nullptr)
        return 0;
    // Reject absurd inputs before any double-to-integer cast (undefined behaviour out of range).
    if (masterRate < 8000.0 || masterRate > 768000.0 || satelliteRate < 8000.0 || satelliteRate > 768000.0 ||
        masterBufferFrames > (1u << 20) || satelliteBufferFrames > (1u << 20))
        return 0;
    const uint32_t t = taps ? taps : N60_CLOCK_DEFAULT_TAPS;
    if (t < 16 || t > N60_CLOCK_MAX_TAPS) return 0;
    const double D = static_cast<double>(1u << halvings);
    // The satellite block and the master block in lane frames, rounded up.
    const uint32_t satBlock = ceilDiv(static_cast<double>(satelliteBufferFrames) * (masterRate / satelliteRate), D);
    const uint32_t masterBlock = ceilDiv(static_cast<double>(masterBufferFrames), D);
    const uint32_t half = t / 2;
    const uint64_t tgt = std::max<uint64_t>(256, 2ull * satBlock + masterBlock + 2ull * half);
    const uint64_t cap = std::max<uint64_t>(2ull * tgt, tgt + satBlock + 2ull * masterBlock + 4ull * t);
    if (cap > N60_CLOCK_MAX_RING_FRAMES) return 0;
    *target = static_cast<uint32_t>(tgt);
    *capacity = static_cast<uint32_t>(cap);
    return 1;
}

n60_satellite *n60_satellite_create(const n60_satellite_config *c) {
    // A v3-sized struct (before the two v4 fields) is still accepted.
    if (c == nullptr || c->structSize < offsetof(n60_satellite_config, anchorLeadFrames) || c->channels == 0 ||
        c->channels > N60_CLOCK_MAX_CHANNELS || !finitePositive(c->masterRate) || !finitePositive(c->satelliteRate))
        return nullptr;
    uint32_t cap = 0, tgt = 0;
    if (!n60_clock_ring_sizing(c->masterRate, c->satelliteRate, c->masterBufferFrames, c->satelliteBufferFrames,
                               c->lowFrequencyHalvings, 0, &cap, &tgt))
        return nullptr;
    auto *s = new (std::nothrow) n60_satellite();
    if (s == nullptr) return nullptr;
    s->leaderStamps = new (std::nothrow) n60_clock_stamp[N60_CLOCK_STAMP_CAPACITY];
    s->memberStamps = new (std::nothrow) n60_clock_stamp[N60_CLOCK_STAMP_CAPACITY];
    if (s->leaderStamps == nullptr || s->memberStamps == nullptr) {
        n60_satellite_destroy(s);
        return nullptr;
    }
    // About one second in at most N60_CLOCK_STAMP_CAPACITY stamps: one stamp every `decimation` blocks.
    s->stampDecimation[0] = std::max<uint32_t>(
        1u, static_cast<uint32_t>(std::ceil(c->masterRate / std::max<uint32_t>(c->masterBufferFrames, 1u) /
                                            static_cast<double>(N60_CLOCK_STAMP_CAPACITY))));
    s->stampDecimation[1] = std::max<uint32_t>(
        1u, static_cast<uint32_t>(std::ceil(c->satelliteRate / std::max<uint32_t>(c->satelliteBufferFrames, 1u) /
                                            static_cast<double>(N60_CLOCK_STAMP_CAPACITY))));
    std::memcpy(&s->cfg, c, std::min<size_t>(c->structSize, sizeof(n60_satellite_config)));
    s->cfg.structSize = sizeof(n60_satellite_config);
    s->targetFrames = tgt;
    n60_clock_resampler_config rc;
    n60_clock_resampler_config_default(&rc, c->masterRate, c->satelliteRate, c->channels);
    // v4 anchored: the two extra fields exist only in a v4-sized struct.
    const bool v4 = c->structSize >= sizeof(n60_satellite_config);
    const bool anchored = (c->flags & N60_CLOCK_SATELLITE_ANCHORED) != 0u && (c->flags & N60_CLOCK_FOLLOW_PROGRAM) == 0u;
    const uint32_t lead = (anchored && v4) ? c->anchorLeadFrames : 0u;
    const uint32_t history = (anchored && v4) ? c->anchorHistoryFrames : 0u;
    const uint32_t D0 = 1u << c->lowFrequencyHalvings;
    uint64_t leadLane = (static_cast<uint64_t>(lead) + D0 - 1) / D0;
    uint64_t historyLane = (static_cast<uint64_t>(history) + D0 - 1) / D0;
    if (anchored) {
        // The head sits leadLane further back, and the master may run historyLane ahead: hold both, twice (a late block of
        // either thread), on top of the v3 ring. Leads too large for the ring limit are clamped (history first, then
        // lead) so the satellite is always created; a clamped lead only makes an early prime wait for frames.
        const uint64_t room = (N60_CLOCK_MAX_RING_FRAMES - cap) / 2u;
        if (leadLane + historyLane > room) {
            leadLane = std::min(leadLane, room);
            historyLane = room - leadLane;
        }
        cap = static_cast<uint32_t>(static_cast<uint64_t>(cap) + 2ull * (leadLane + historyLane));
    }
    s->anchored = anchored;
    s->delayLane = static_cast<double>(tgt + leadLane);
    rc.capacityFrames = cap;
    rc.targetFillFrames = tgt;
    rc.lowFrequencyHalvings = c->lowFrequencyHalvings;
    n60_clock_follower_config fc;
    n60_clock_follower_config_default(&fc, c->masterRate, c->satelliteRate, static_cast<double>(tgt));
    if ((c->flags & N60_CLOCK_FOLLOW_PROGRAM) != 0u) n60_clock_follower_config_program(&fc);
    s->masterDll = n60_clock_dll_create(c->masterRate, 0.0);
    s->satDll = n60_clock_dll_create(c->satelliteRate, 0.0);
    s->follower = n60_clock_follower_create(&fc);
    s->resampler = n60_clock_resampler_create(&rc);
    if (!s->masterDll || !s->satDll || !s->follower || !s->resampler) {
        n60_satellite_destroy(s);
        return nullptr;
    }
    n60::clockinternal::resamplerSetAnchoredMode(s->resampler, s->anchored);
    const double D = static_cast<double>(1u << c->lowFrequencyHalvings);
    // Anchored: the head sits delayLane lane frames behind the frame the master presents; the half-band stages of a
    // low-frequency lane add their delay on top (the kernel itself is zero-phase about the head).
    const double inputFrames = s->anchored
        ? s->delayLane * D + (n60_clock_resampler_latency_frames(s->resampler) -
                              static_cast<double>(rc.taps ? rc.taps : N60_CLOCK_DEFAULT_TAPS) / 2.0 * D)
        : n60_clock_resampler_latency_frames(s->resampler) + static_cast<double>(tgt) * D;
    s->latency = inputFrames * (c->satelliteRate / c->masterRate);
    // The read head is where the kernel is centred; the half-band stages of a low-frequency lane delay the output past it.
    s->stampShiftFrames = n60_clock_resampler_latency_frames(s->resampler) -
                          static_cast<double>(rc.taps ? rc.taps : N60_CLOCK_DEFAULT_TAPS) / 2.0 * D;
    s->pMasterRate.store(c->masterRate, std::memory_order_relaxed);
    s->pSatRate.store(c->satelliteRate, std::memory_order_relaxed);
    return s;
}

void n60_satellite_destroy(n60_satellite *s) {
    if (s == nullptr) return;
    n60_clock_dll_destroy(s->masterDll);
    n60_clock_dll_destroy(s->satDll);
    n60_clock_follower_destroy(s->follower);
    n60_clock_resampler_destroy(s->resampler);
    delete[] s->leaderStamps;
    delete[] s->memberStamps;
    delete s;
}

N60_RT_NONBLOCKING_C uint32_t n60_satellite_push(n60_satellite *s, const float *in, uint32_t frames, double host) {
    if (s == nullptr) return 0;
    if (!(std::isfinite(host) && host > 0.0)) s->masterInvalid.fetch_add(1, std::memory_order_relaxed);
    n60_clock_dll_update(s->masterDll, frames, host);
    if (std::isfinite(host) && host > 0.0) {
        const uint32_t gen = s->stampArm.load(std::memory_order_acquire);
        if (gen != s->leaderGen) {  // armed or re-armed: restart the window
            s->leaderGen = gen;
            s->leaderSkip = 0;
            if ((gen & 1u) != 0u) s->leaderCount.store(0, std::memory_order_release);  // a disarm keeps the window
        }
        const uint32_t n = s->leaderCount.load(std::memory_order_relaxed);
        if ((gen & 1u) != 0u && n < N60_CLOCK_STAMP_CAPACITY && s->leaderSkip++ % s->stampDecimation[0] == 0u) {
            const uint64_t w = n60::clockinternal::resamplerWriteIndex(s->resampler);
            s->leaderStamps[n] = n60_clock_stamp{host, static_cast<double>(w) * static_cast<double>(1u << s->cfg.lowFrequencyHalvings)};
            s->leaderCount.store(n + 1u, std::memory_order_release);
        }
    }
    if (s->anchored && std::isfinite(host) && host > 0.0) {
        const uint64_t w0 = n60::clockinternal::resamplerWriteIndex(s->resampler);
        const uint32_t seq = s->anchorSeq.load(std::memory_order_relaxed);
        s->anchorSeq.store(seq + 1u, std::memory_order_relaxed);  // odd: write in progress
        std::atomic_thread_fence(std::memory_order_release);
        s->anchorWrite.store(w0, std::memory_order_relaxed);
        s->anchorHost.store(host, std::memory_order_relaxed);
        s->anchorSeq.store(seq + 2u, std::memory_order_release);
    }
    return n60_clock_resampler_push(s->resampler, in, frames);
}

N60_RT_NONBLOCKING_C uint32_t n60_satellite_render(n60_satellite *s, float *out, uint32_t frames, double host) {
    if (s == nullptr || out == nullptr || frames == 0) return 0;
    if (s->relockRequest.exchange(false, std::memory_order_relaxed)) {
        n60_clock_follower_reset(s->follower);
        s->seenLoss = 0;
        s->seenLockCount = 0;
        n60_clock_dll_reset(s->satDll);
        n60_clock_resampler_restart(s->resampler);  // the device was stopped: silent already, so no fade-out
        s->haveHost = false;
        ++s->relocks;
    }
    if (!(std::isfinite(host) && host > 0.0)) ++s->satInvalid;
    n60_clock_dll_update(s->satDll, frames, host);
    double dt = static_cast<double>(frames) / s->cfg.satelliteRate;
    if (s->haveHost && std::isfinite(host) && host > s->lastHost) dt = host - s->lastHost;
    if (std::isfinite(host)) {
        s->lastHost = host;
        s->haveHost = true;
    }
    n60_clock_resampler_status rs;
    n60_clock_resampler_status_get(s->resampler, &rs);
    // Program mode holds the trim at zero error while the ring is unprimed (no integral wind-up before the first block).
    const bool program = (s->cfg.flags & N60_CLOCK_FOLLOW_PROGRAM) != 0u;
    // A satellite that has not yet seen two blocks reports the nominal rate, which keeps the follower unlocked on the
    // measured ratio only until the DLLs have data; it needs lock-window seconds of stable ratio either way.
    double fill = (program && rs.primed == 0u) ? static_cast<double>(s->targetFrames) : static_cast<double>(rs.fillFrames);
    double anchorPos = std::numeric_limits<double>::quiet_NaN();
    if (s->anchored && std::isfinite(host) && host > 0.0 && n60_clock_dll_updates(s->masterDll) >= 2) {
        const uint32_t seq0 = s->anchorSeq.load(std::memory_order_acquire);
        const uint64_t w0 = s->anchorWrite.load(std::memory_order_relaxed);
        const double t0 = s->anchorHost.load(std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_acquire);
        const uint32_t seq1 = s->anchorSeq.load(std::memory_order_relaxed);
        if ((seq0 & 1u) == 0u && seq0 == seq1 && seq0 != 0u) {
            const double lanesPerSecond = n60_clock_dll_rate(s->masterDll) / static_cast<double>(1u << s->cfg.lowFrequencyHalvings);
            const double virtualWrite = static_cast<double>(w0) + (host - t0) * lanesPerSecond;
            anchorPos = virtualWrite - s->delayLane;
            // The trim steers the host-time fill; shifted so the follower's own target (targetFrames) is the anchored delay.
            fill = n60::clockinternal::resamplerPrimed(s->resampler)
                       ? virtualWrite - n60::clockinternal::resamplerReadPosition(s->resampler) - s->delayLane +
                             static_cast<double>(s->targetFrames)
                       : static_cast<double>(s->targetFrames);
        }
    }
    if (s->anchored) {
        s->anchorMisses = std::isfinite(anchorPos) ? 0u : std::min(s->anchorMisses + 1u, kAnchorFallbackBlocks);
    }
    n60::clockinternal::resamplerSetAnchor(s->resampler, anchorPos, s->anchorMisses >= kAnchorFallbackBlocks);
    const uint32_t state = n60_clock_follower_update(
        s->follower, n60_clock_dll_rate(s->masterDll), n60_clock_dll_rate(s->satDll), fill,
        rs.overruns + rs.underruns, dt);
    n60_clock_follower_status fs;
    n60_clock_follower_status_get(s->follower, &fs);
    if (fs.lossCount != s->seenLoss) {
        s->seenLoss = fs.lossCount;
        n60_clock_resampler_recentre(s->resampler);  // lost lock: fade out, then re-prime behind a fade-in
    }
    if (fs.lockCount != s->seenLockCount) {
        // Just locked, still muted: re-centre the ring so the fade-in starts at the target fill, however far the ratio
        // estimate let it wander while the lock window ran (a 100 ppm error over a few seconds is a thousand frames at 384 kHz).
        s->seenLockCount = fs.lockCount;
        // Program mode never restarts: the output is playing and the ratio is already continuous (v3).
        if ((s->cfg.flags & N60_CLOCK_FOLLOW_PROGRAM) == 0u) n60_clock_resampler_restart(s->resampler);
    }
    if (std::isfinite(host) && host > 0.0) {
        const uint32_t gen = s->stampArm.load(std::memory_order_acquire);
        if (gen != s->memberGen) {
            s->memberGen = gen;
            s->memberSkip = 0;
            if ((gen & 1u) != 0u) s->memberCount.store(0, std::memory_order_release);
        }
        const uint32_t n = s->memberCount.load(std::memory_order_relaxed);
        // Only a primed, unmuted head presents graph frames; an unlocked satellite is silent and says nothing about timing.
        if ((gen & 1u) != 0u && n < N60_CLOCK_STAMP_CAPACITY && n60::clockinternal::resamplerPrimed(s->resampler) &&
            (state == N60_CLOCK_STATE_LOCKED || state == N60_CLOCK_STATE_BYPASS) && s->memberSkip++ % s->stampDecimation[1] == 0u) {
            const double head = n60::clockinternal::resamplerReadPosition(s->resampler);
            s->memberStamps[n] = n60_clock_stamp{
                host, head * static_cast<double>(1u << s->cfg.lowFrequencyHalvings) - s->stampShiftFrames};
            s->memberCount.store(n + 1u, std::memory_order_release);
        }
    }
    n60_clock_control ctl{};
    ctl.ratioPpm = fs.ratioPpm;
    ctl.bypass = fs.bypass;
    ctl.mute = (fs.mute != 0 || s->muted.load(std::memory_order_relaxed) != 0) ? 1u : 0u;
    const uint32_t made = n60_clock_resampler_pull(s->resampler, out, frames, &ctl);
    n60_clock_resampler_status_get(s->resampler, &rs);
    s->pState.store(state, std::memory_order_relaxed);
    s->pPrimed.store(rs.primed, std::memory_order_relaxed);
    s->pRatio.store(fs.ratioPpm, std::memory_order_relaxed);
    s->pMeasured.store(fs.measuredPpm, std::memory_order_relaxed);
    s->pFill.store(fs.fillError, std::memory_order_relaxed);
    s->pMasterRate.store(n60_clock_dll_rate(s->masterDll), std::memory_order_relaxed);
    s->pSatRate.store(n60_clock_dll_rate(s->satDll), std::memory_order_relaxed);
    s->pLock.store(fs.lockCount, std::memory_order_relaxed);
    s->pLoss.store(fs.lossCount, std::memory_order_relaxed);
    s->pOver.store(rs.overruns, std::memory_order_relaxed);
    s->pUnder.store(rs.underruns, std::memory_order_relaxed);
    s->pDropped.store(rs.droppedFrames, std::memory_order_relaxed);
    s->pStarved.store(rs.starvedFrames, std::memory_order_relaxed);
    s->pRelock.store(s->relocks, std::memory_order_relaxed);
    s->pInvalid.store(s->satInvalid, std::memory_order_relaxed);
    s->pFillFrames.store(rs.fillFrames, std::memory_order_relaxed);
    return made;
}

void n60_satellite_relock(n60_satellite *s) {
    if (s == nullptr) return;
    n60::clockinternal::resamplerRearmStartupGate(s->resampler);  // E37 G30: the restart's start-up drops are not overruns
    s->relockRequest.store(true, std::memory_order_relaxed);
}

void n60_satellite_set_muted(n60_satellite *s, uint32_t muted) {
    if (s != nullptr) s->muted.store(muted ? 1u : 0u, std::memory_order_relaxed);
}

void n60_satellite_status_get(const n60_satellite *s, n60_satellite_status *o) {
    if (o == nullptr) return;
    *o = n60_satellite_status{};
    if (s == nullptr) return;
    o->state = s->pState.load(std::memory_order_relaxed);
    o->primed = s->pPrimed.load(std::memory_order_relaxed);
    o->ratioPpm = s->pRatio.load(std::memory_order_relaxed);
    o->measuredPpm = s->pMeasured.load(std::memory_order_relaxed);
    o->fillError = s->pFill.load(std::memory_order_relaxed);
    o->masterMeasuredRate = s->pMasterRate.load(std::memory_order_relaxed);
    o->satelliteMeasuredRate = s->pSatRate.load(std::memory_order_relaxed);
    o->latencyFrames = s->latency;
    o->lockCount = s->pLock.load(std::memory_order_relaxed);
    o->lossCount = s->pLoss.load(std::memory_order_relaxed);
    o->overruns = s->pOver.load(std::memory_order_relaxed);
    o->underruns = s->pUnder.load(std::memory_order_relaxed);
    o->droppedFrames = s->pDropped.load(std::memory_order_relaxed);
    o->starvedFrames = s->pStarved.load(std::memory_order_relaxed);
    o->relockCount = s->pRelock.load(std::memory_order_relaxed);
    o->hostTimeInvalidBlocks = s->masterInvalid.load(std::memory_order_relaxed) + s->pInvalid.load(std::memory_order_relaxed);
    o->fillFrames = s->pFillFrames.load(std::memory_order_relaxed);
}

void n60_satellite_stamps_arm(n60_satellite *s, uint32_t armed) {
    if (s == nullptr) return;
    // Generation: odd while armed. Every call moves it, so even a repeated arm restarts both windows.
    const uint32_t g = s->stampArm.load(std::memory_order_relaxed);
    uint32_t next = g + 1u;
    if ((next & 1u) != (armed ? 1u : 0u)) ++next;
    if (next == 0u) next = armed ? 1u : 2u;
    s->stampArm.store(next, std::memory_order_release);
}

uint32_t n60_satellite_stamps_read(const n60_satellite *s, n60_clock_stamp *leader, uint32_t leaderCapacity,
                                   uint32_t *leaderCount, n60_clock_stamp *member, uint32_t memberCapacity,
                                   uint32_t *memberCount) {
    uint32_t a = 0, b = 0;
    if (s != nullptr) {
        a = std::min(s->leaderCount.load(std::memory_order_acquire), leaderCapacity);
        b = std::min(s->memberCount.load(std::memory_order_acquire), memberCapacity);
        if (leader != nullptr && a > 0) std::memcpy(leader, s->leaderStamps, a * sizeof(n60_clock_stamp));
        if (member != nullptr && b > 0) std::memcpy(member, s->memberStamps, b * sizeof(n60_clock_stamp));
    }
    if (leaderCount != nullptr) *leaderCount = a;
    if (memberCount != nullptr) *memberCount = b;
    return (a >= N60_CLOCK_OFFSET_MIN_STAMPS && b >= N60_CLOCK_OFFSET_MIN_STAMPS) ? 1u : 0u;
}

double n60_satellite_latency_frames(const n60_satellite *s) { return s ? s->latency : 0.0; }

}  // extern "C"
