// E37 S2: one satellite output's path (two DLLs, follower, resampler) and the ring sizing rule. See n60/clock.h.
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
#include <cstring>
#include <new>

#include "n60/clock.h"

namespace {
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
    if (c == nullptr || c->structSize < sizeof(n60_satellite_config) || c->channels == 0 ||
        c->channels > N60_CLOCK_MAX_CHANNELS || !finitePositive(c->masterRate) || !finitePositive(c->satelliteRate))
        return nullptr;
    uint32_t cap = 0, tgt = 0;
    if (!n60_clock_ring_sizing(c->masterRate, c->satelliteRate, c->masterBufferFrames, c->satelliteBufferFrames,
                               c->lowFrequencyHalvings, 0, &cap, &tgt))
        return nullptr;
    auto *s = new (std::nothrow) n60_satellite();
    if (s == nullptr) return nullptr;
    s->cfg = *c;
    s->targetFrames = tgt;
    n60_clock_resampler_config rc;
    n60_clock_resampler_config_default(&rc, c->masterRate, c->satelliteRate, c->channels);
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
    const double D = static_cast<double>(1u << c->lowFrequencyHalvings);
    const double inputFrames = n60_clock_resampler_latency_frames(s->resampler) + static_cast<double>(tgt) * D;
    s->latency = inputFrames * (c->satelliteRate / c->masterRate);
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
    delete s;
}

uint32_t n60_satellite_push(n60_satellite *s, const float *in, uint32_t frames, double host) {
    if (s == nullptr) return 0;
    if (!(std::isfinite(host) && host > 0.0)) s->masterInvalid.fetch_add(1, std::memory_order_relaxed);
    n60_clock_dll_update(s->masterDll, frames, host);
    return n60_clock_resampler_push(s->resampler, in, frames);
}

uint32_t n60_satellite_render(n60_satellite *s, float *out, uint32_t frames, double host) {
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
    const uint32_t state = n60_clock_follower_update(
        s->follower, n60_clock_dll_rate(s->masterDll), n60_clock_dll_rate(s->satDll), (program && rs.primed == 0u) ? static_cast<double>(s->targetFrames) : static_cast<double>(rs.fillFrames),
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
    if (s != nullptr) s->relockRequest.store(true, std::memory_order_relaxed);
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

double n60_satellite_latency_frames(const n60_satellite *s) { return s ? s->latency : 0.0; }

}  // extern "C"
