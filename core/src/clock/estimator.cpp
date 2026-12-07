// E37 S1: per-device delay-locked loop and the satellite follower policy. See n60/clock.h for the contract.
// Realtime subset: update functions allocate nothing, take no lock, and make no system call; only create allocates.
#include <atomic>
#include <cmath>
#include <cstring>
#include <new>

#include "n60/clock.h"

static_assert(std::atomic<double>::is_always_lock_free && std::atomic<uint64_t>::is_always_lock_free,
              "clock atomics must be lock-free");

namespace {
constexpr double kPi = 3.14159265358979323846;
inline double clampd(double v, double lo, double hi) { return v < lo ? lo : (v > hi ? hi : v); }
inline bool finitePositive(double v) { return std::isfinite(v) && v > 0.0; }
}  // namespace

struct n60_clock_dll {
    double nominal = 48000.0;
    double bandwidth = 0.1;
    // Owner-thread state.
    double origin = 0.0;
    double lastT = 0.0;     // seconds since the origin of the last accepted block
    double tPred = 0.0;     // predicted start of the block just reported
    double per = 0.0;       // seconds per frame
    uint32_t prevFrames = 0;
    uint64_t count = 0;
    // Published.
    std::atomic<double> rate{48000.0};
    std::atomic<uint64_t> updates{0};
};

extern "C" {

uint32_t n60_clock_abi_version(void) { return N60_CLOCK_ABI_VERSION; }

n60_clock_dll *n60_clock_dll_create(double nominalRate, double bandwidthHz) {
    if (!finitePositive(nominalRate)) return nullptr;
    auto *d = new (std::nothrow) n60_clock_dll();
    if (d == nullptr) return nullptr;
    d->nominal = nominalRate;
    d->bandwidth = finitePositive(bandwidthHz) ? bandwidthHz : 0.1;
    n60_clock_dll_reset(d);
    return d;
}

void n60_clock_dll_destroy(n60_clock_dll *dll) { delete dll; }

N60_RT_NONBLOCKING_C void n60_clock_dll_reset(n60_clock_dll *d) {
    if (d == nullptr) return;
    d->origin = d->lastT = d->tPred = 0.0;
    d->per = 1.0 / d->nominal;
    d->prevFrames = 0;
    d->count = 0;
    d->rate.store(d->nominal, std::memory_order_relaxed);
    d->updates.store(0, std::memory_order_relaxed);
}

N60_RT_NONBLOCKING_C void n60_clock_dll_update(n60_clock_dll *d, uint32_t frames, double hostSeconds) {
    if (d == nullptr || frames == 0 || !std::isfinite(hostSeconds)) return;
    if (d->count == 0) {
        d->origin = hostSeconds;
        d->lastT = d->tPred = 0.0;
        d->per = 1.0 / d->nominal;
        d->prevFrames = frames;
        d->count = 1;
        d->updates.store(1, std::memory_order_relaxed);
        return;
    }
    const double t = hostSeconds - d->origin;
    if (!(t > d->lastT)) return;
    d->lastT = t;
    const double block = d->per * d->prevFrames;
    d->tPred += block;
    const double e = t - d->tPred;
    // A wider loop while the estimate is young (about ten loop periods), then the configured bandwidth.
    const double young = clampd(1.0 - t * d->bandwidth / 10.0, 0.0, 1.0);
    const double bw = d->bandwidth * (1.0 + 7.0 * young);
    const double w = 2.0 * kPi * bw * block;
    d->tPred += 1.41421356237309505 * w * e;
    d->per += w * w * e / static_cast<double>(d->prevFrames);
    // A period far from nominal means the timestamps are not this device's clock (a stalled or jumped time stamp, or a
    // device that changed rate): the estimate is dropped and the next block starts a new measurement at the nominal
    // rate. The published rate returns to nominal and `updates` to 0, which the follower reads as "not credible" and
    // unlocks on (E37 G3: documented, behaviour unchanged).
    if (!(d->per > 0.5 / d->nominal && d->per < 2.0 / d->nominal)) {
        d->count = 0;
        d->rate.store(d->nominal, std::memory_order_relaxed);
        d->updates.store(0, std::memory_order_relaxed);
        return;
    }
    d->prevFrames = frames;
    ++d->count;
    d->rate.store(1.0 / d->per, std::memory_order_relaxed);
    d->updates.store(d->count, std::memory_order_relaxed);
}

N60_RT_NONBLOCKING_C double n60_clock_dll_rate(const n60_clock_dll *d) { return d ? d->rate.load(std::memory_order_relaxed) : 0.0; }
N60_RT_NONBLOCKING_C uint64_t n60_clock_dll_updates(const n60_clock_dll *d) { return d ? d->updates.load(std::memory_order_relaxed) : 0; }

}  // extern "C"

struct n60_clock_follower {
    n60_clock_follower_config cfg{};
    double nominalRatio = 1.0;
    bool equalRates = false;
    n60_clock_follower_status st{};
    double applied = 0.0;
    double integral = 0.0;
    double winMin = 0.0, winMax = 0.0, winElapsed = 0.0;
    double bypassTimer = 0.0;
    uint64_t lastXruns = 0;
    bool haveXruns = false;
};

namespace {
bool configValid(const n60_clock_follower_config &c) {
    return finitePositive(c.masterRate) && finitePositive(c.satelliteRate) && finitePositive(c.fillTargetFrames) &&
           finitePositive(c.maxRatioPpm) && finitePositive(c.lockWindowSeconds) && finitePositive(c.lockSpreadPpm) &&
           finitePositive(c.bypassEnterPpm) && finitePositive(c.bypassLeavePpm) && c.bypassLeavePpm >= c.bypassEnterPpm &&
           finitePositive(c.bypassSettleSeconds) && std::isfinite(c.trimPpmPerFill) && c.trimPpmPerFill >= 0.0 &&
           std::isfinite(c.trimIntegralPpmPerSecond) && c.trimIntegralPpmPerSecond >= 0.0 && finitePositive(c.trimLimitPpm) &&
           finitePositive(c.slewPpmPerSecond) && finitePositive(c.fillLimit);
}
bool programMode(const n60_clock_follower *f) { return (f->cfg.flags & N60_CLOCK_FOLLOW_PROGRAM) != 0u; }
void clearLock(n60_clock_follower *f) {
    f->bypassTimer = 0.0;
    f->st.bypass = 0;
    f->st.mute = 1;
    if (programMode(f)) {
        // Program audio keeps playing: the applied ratio and the trim survive a lost lock (the ratio is still the best
        // estimate), and nothing mutes.
        f->st.mute = 0;
        return;
    }
    f->applied = 0.0;
    f->integral = 0.0;
    f->st.ratioPpm = 0.0;
}
}  // namespace

extern "C" {

void n60_clock_follower_config_program(n60_clock_follower_config *c) {
    if (c == nullptr) return;
    c->flags |= N60_CLOCK_FOLLOW_PROGRAM;
    c->trimPpmPerFill = 300.0;
    c->trimIntegralPpmPerSecond = 90.0;
    c->trimLimitPpm = 1000.0;
    c->slewPpmPerSecond = 120.0;
    c->maxRatioPpm = 1000.0;  // the legacy controller's limit: a tap or output clock up to 1,000 ppm off still plays
}

void n60_clock_follower_config_default(n60_clock_follower_config *c, double masterRate, double satelliteRate,
                                       double fillTargetFrames) {
    if (c == nullptr) return;
    std::memset(c, 0, sizeof *c);
    c->structSize = sizeof *c;
    c->masterRate = masterRate;
    c->satelliteRate = satelliteRate;
    c->fillTargetFrames = fillTargetFrames;
    c->maxRatioPpm = 500.0;
    c->lockWindowSeconds = 3.0;
    c->lockSpreadPpm = 3.0;
    c->bypassEnterPpm = 0.1;
    c->bypassLeavePpm = 0.5;
    c->bypassSettleSeconds = 60.0;
    c->trimPpmPerFill = 1.0;
    c->trimIntegralPpmPerSecond = 0.02;
    c->trimLimitPpm = 50.0;
    c->slewPpmPerSecond = 20.0;
    c->fillLimit = 0.75;
}

n60_clock_follower *n60_clock_follower_create(const n60_clock_follower_config *cfg) {
    if (cfg == nullptr || cfg->structSize < sizeof(n60_clock_follower_config) || !configValid(*cfg)) return nullptr;
    auto *f = new (std::nothrow) n60_clock_follower();
    if (f == nullptr) return nullptr;
    f->cfg = *cfg;
    f->nominalRatio = cfg->masterRate / cfg->satelliteRate;
    f->equalRates = std::fabs(f->nominalRatio - 1.0) < 1e-9;
    n60_clock_follower_reset(f);
    return f;
}

void n60_clock_follower_destroy(n60_clock_follower *f) { delete f; }

N60_RT_NONBLOCKING_C void n60_clock_follower_reset(n60_clock_follower *f) {
    if (f == nullptr) return;
    f->st = n60_clock_follower_status{};
    f->st.state = N60_CLOCK_STATE_UNLOCKED;
    clearLock(f);
    f->applied = 0.0;  // a fresh session: program mode keeps the ratio and trim only across a lost lock, not a reset
    f->integral = 0.0;
    f->st.ratioPpm = 0.0;
    f->haveXruns = false;
}

N60_RT_NONBLOCKING_C uint32_t n60_clock_follower_update(n60_clock_follower *f, double masterRate, double satelliteRate, double fillFrames,
                                   uint64_t xruns, double dt) {
    if (f == nullptr) return N60_CLOCK_STATE_UNLOCKED;
    const n60_clock_follower_config &c = f->cfg;
    n60_clock_follower_status &s = f->st;
    if (!finitePositive(dt)) return s.state;
    const bool xrunSeen = f->haveXruns && xruns != f->lastXruns;
    f->lastXruns = xruns;
    f->haveXruns = true;
    if (!finitePositive(masterRate) || !finitePositive(satelliteRate) || !std::isfinite(fillFrames)) {
        if (s.state >= N60_CLOCK_STATE_LOCKED) ++s.lossCount;
        s.state = N60_CLOCK_STATE_UNLOCKED;
        clearLock(f);
        return s.state;
    }
    const double raw = ((masterRate / satelliteRate) / f->nominalRatio - 1.0) * 1e6;
    const double err = (fillFrames - c.fillTargetFrames) / c.fillTargetFrames;
    s.measuredPpm = raw;
    s.fillError = err;
    const bool credible = std::fabs(raw) <= c.maxRatioPpm;

    if (programMode(f)) {
        // Program mode (v3): the state machine still runs (lock, loss) for diagnostics and the resampler's re-prime, but
        // the applied ratio is one law in every state and nothing mutes.
        if (s.state >= N60_CLOCK_STATE_LOCKED && (!credible || std::fabs(err) > c.fillLimit || xrunSeen)) {
            ++s.lossCount;
            s.state = N60_CLOCK_STATE_UNLOCKED;
        } else if (s.state == N60_CLOCK_STATE_UNLOCKED) {
            if (credible) {
                s.state = N60_CLOCK_STATE_LOCKING;
                f->winMin = f->winMax = raw;
                f->winElapsed = 0.0;
            }
        } else if (s.state == N60_CLOCK_STATE_LOCKING) {
            if (!credible || xrunSeen) {
                s.state = N60_CLOCK_STATE_UNLOCKED;
            } else {
                f->winMin = raw < f->winMin ? raw : f->winMin;
                f->winMax = raw > f->winMax ? raw : f->winMax;
                if (f->winMax - f->winMin > c.lockSpreadPpm) {
                    f->winMin = f->winMax = raw;
                    f->winElapsed = 0.0;
                } else {
                    f->winElapsed += dt;
                    if (f->winElapsed >= c.lockWindowSeconds) {
                        s.state = N60_CLOCK_STATE_LOCKED;
                        ++s.lockCount;
                    }
                }
            }
        } else {
            s.state = N60_CLOCK_STATE_LOCKED;  // no bypass in program mode
        }
        f->integral = clampd(f->integral + c.trimIntegralPpmPerSecond * err * dt, -c.trimLimitPpm, c.trimLimitPpm);
        const double trim = clampd(c.trimPpmPerFill * err + f->integral, -c.trimLimitPpm, c.trimLimitPpm);
        const double maxStep = c.slewPpmPerSecond * dt;
        f->applied += clampd((credible ? raw : 0.0) + trim - f->applied, -maxStep, maxStep);
        s.bypass = 0;
        s.mute = 0;
        s.ratioPpm = f->applied;
        return s.state;
    }

    if (s.state >= N60_CLOCK_STATE_LOCKED) {
        if (!credible || std::fabs(err) > c.fillLimit || xrunSeen) {
            ++s.lossCount;
            s.state = N60_CLOCK_STATE_UNLOCKED;
            clearLock(f);
            return s.state;
        }
    }

    switch (s.state) {
    case N60_CLOCK_STATE_UNLOCKED:
        clearLock(f);
        if (credible) {
            s.state = N60_CLOCK_STATE_LOCKING;
            f->winMin = f->winMax = raw;
            f->winElapsed = 0.0;
            f->applied = raw;  // the satellite is muted, but the ring should already drain at the measured ratio
        }
        break;
    case N60_CLOCK_STATE_LOCKING:
        if (!credible || xrunSeen) {
            s.state = N60_CLOCK_STATE_UNLOCKED;
            clearLock(f);
            break;
        }
        f->applied = raw;
        f->winMin = raw < f->winMin ? raw : f->winMin;
        f->winMax = raw > f->winMax ? raw : f->winMax;
        if (f->winMax - f->winMin > c.lockSpreadPpm) {
            f->winMin = f->winMax = raw;
            f->winElapsed = 0.0;
            break;
        }
        f->winElapsed += dt;
        if (f->winElapsed >= c.lockWindowSeconds) {
            s.state = N60_CLOCK_STATE_LOCKED;
            ++s.lockCount;
            f->applied = raw;  // the satellite is still muted: no slew on the first value
            f->integral = 0.0;
            f->bypassTimer = 0.0;
            s.mute = 0;
        }
        break;
    case N60_CLOCK_STATE_LOCKED: {
        f->integral = clampd(f->integral + c.trimIntegralPpmPerSecond * err * dt, -c.trimLimitPpm, c.trimLimitPpm);
        const double trim = clampd(c.trimPpmPerFill * err + f->integral, -c.trimLimitPpm, c.trimLimitPpm);
        const double maxStep = c.slewPpmPerSecond * dt;
        f->applied += clampd(raw + trim - f->applied, -maxStep, maxStep);
        if (f->equalRates && std::fabs(raw) < c.bypassEnterPpm) {
            f->bypassTimer += dt;
        } else {
            f->bypassTimer = 0.0;
        }
        if (f->bypassTimer >= c.bypassSettleSeconds) {
            s.state = N60_CLOCK_STATE_BYPASS;
            f->applied = 0.0;
            f->integral = 0.0;
        }
        break;
    }
    case N60_CLOCK_STATE_BYPASS:
        f->applied = 0.0;
        if (std::fabs(raw) > c.bypassLeavePpm) {
            s.state = N60_CLOCK_STATE_LOCKED;
            f->applied = 0.0;  // leaving bypass starts from the exact ratio and slews to the tracked one (E37 G3)
            f->bypassTimer = 0.0;
        }
        break;
    default:
        s.state = N60_CLOCK_STATE_UNLOCKED;
        break;
    }
    s.bypass = s.state == N60_CLOCK_STATE_BYPASS ? 1u : 0u;
    s.mute = s.state >= N60_CLOCK_STATE_LOCKED ? 0u : 1u;
    s.ratioPpm = f->applied;
    return s.state;
}

N60_RT_NONBLOCKING_C void n60_clock_follower_status_get(const n60_clock_follower *f, n60_clock_follower_status *out) {
    if (out == nullptr) return;
    if (f == nullptr) {
        *out = n60_clock_follower_status{};
        return;
    }
    *out = f->st;
}

}  // extern "C"
