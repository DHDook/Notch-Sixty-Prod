// E14 S2: the UPMIX stage. See stage.hpp for the realtime documentation and n60/graph.h for the contract.
#include "stage.hpp"

#include <algorithm>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstring>
#include <new>

#include "upmix.hpp"
#include "../platform/rt_libc.hpp"

namespace n60::upmixstage {
namespace {

constexpr size_t kAlign = 64;
size_t up(size_t v) { return (v + (kAlign - 1)) & ~(kAlign - 1); }
bool isInt(float v) { return std::isfinite(v) && v == std::floor(v); }

constexpr uint32_t kMaxLanes = N60_LAYOUT_MAX_CHANNELS;

struct Shared {
    upmix::Engine engine;
    uint32_t lanes = 0;            // mask lanes
    uint32_t n = 0, mask = 0;      // delay ring length (the latency) and its mask
    uint32_t fadeFrames = 1;       // the latency (G9: the fade ends as the first detected sample leaves the delay ring)
    uint32_t returnFrames = 1;     // 2 s
    uint32_t idleTail = 0;         // frames of exact-zero input until every mask lane is exact zero (E14 S4, G8)
    uint32_t ringPos = 0;
    uint32_t silence = 0;          // frames since the last sample above the threshold on a non-front lane (capped)
    uint32_t mixPos = 0;           // 0 = upmix .. fadeFrames = pass-through
    uint32_t target = 0;           // 0 upmix, 1 pass-through
    uint32_t epoch = 0;
    uint32_t frontL = 0, frontR = 0;  // mask indexes of the front pair
    float seen = 0.0f;             // strength last handed to the engine
    size_t ringOff = 0, scratchOff = 0;  // byte offsets from the shared base
    uint32_t lane[kMaxLanes] = {};       // graph lane of each mask index
    uint8_t watch[kMaxLanes] = {};       // 1 for a lane the detector reads (every lane but the front pair)
    std::atomic<uint32_t> rbState{N60_UPMIX_STATE_UPMIXING};
    std::atomic<float> rbStrength{0.0f};
    std::atomic<float> rbMix{0.0f};
    std::atomic<uint64_t> rbEngaged{0};
};

static_assert(std::atomic<float>::is_always_lock_free && std::atomic<uint32_t>::is_always_lock_free
                  && std::atomic<uint64_t>::is_always_lock_free,
              "the readback atomics live in the snapshot arena and are read from the control thread");

struct Layout {
    size_t engine = 0, ring = 0, scratch = 0, total = 0;
};

bool configOf(const float *p, uint64_t laneMask, double rate, n60_upmix_config &cfg) {
    std::memset(&cfg, 0, sizeof cfg);
    cfg.structSize = sizeof(n60_upmix_config);
    const uint32_t lanes = static_cast<uint32_t>(std::popcount(laneMask));
    if (lanes < 2 || lanes > kMaxLanes) return false;
    cfg.channelCount = lanes;
    for (uint32_t k = 0; k < lanes; ++k) cfg.roles[k] = static_cast<uint32_t>(p[kFixedParams + k]);
    cfg.sampleRate = rate;
    cfg.strength = p[0];
    cfg.seed = static_cast<uint32_t>(p[1]);
    return true;
}

Layout layoutOf(uint32_t lanes, uint32_t n, size_t engineFloats) {
    Layout L;
    L.engine = up(sizeof(Shared));
    L.ring = L.engine + up(engineFloats * sizeof(float));
    L.scratch = L.ring + up(sizeof(float) * size_t(lanes) * n);
    L.total = L.scratch + up(sizeof(float) * size_t(lanes + 3) * kRunFrames);  // lanes, mix, two constant-power gains
    return L;
}

uint32_t stateOf(const Shared &S) N60_RT_NONBLOCKING {
    if (S.target == 0) return S.mixPos == 0 ? N60_UPMIX_STATE_UPMIXING : N60_UPMIX_STATE_TO_UPMIX;
    return S.mixPos == S.fadeFrames ? N60_UPMIX_STATE_PASSING : N60_UPMIX_STATE_TO_PASS;
}

}  // namespace

uint32_t paramCount(uint64_t laneMask) { return kFixedParams + static_cast<uint32_t>(std::popcount(laneMask)); }

bool paramOk(uint32_t i, float v) N60_RT_NONBLOCKING {
    switch (i) {
        case 0: return std::isfinite(v) && v >= 0.0f && v <= 1.0f;
        case 1: return isInt(v) && v >= 0.0f && v <= 16777215.0f;
        default: return isInt(v) && v >= 0.0f && v <= static_cast<float>(N60_ROLE_CUSTOM_1 + 15);
    }
}

bool stageOk(const float *p, uint64_t laneMask, double rate) {
    n60_upmix_config cfg;
    if (!configOf(p, laneMask, rate, cfg)) return false;
    return upmix::Engine::arenaFloats(cfg) != 0;  // front pair present, no role twice, a frame length at this rate
}

size_t sharedBytes(const float *p, uint64_t laneMask, double rate) {
    n60_upmix_config cfg;
    if (!configOf(p, laneMask, rate, cfg)) return 0;
    return layoutOf(cfg.channelCount, upmix::Engine::frameLengthFor(rate), upmix::Engine::arenaFloats(cfg)).total;
}

void init(SnapHeader *h, const StageRec &r) {
    uint8_t *base = sharedState(h, r);
    const float *p = paramsOf(h, r);
    Shared &S = *new (base) Shared{};
    n60_upmix_config cfg;
    configOf(p, r.laneMask, h->sampleRate, cfg);  // validated at build
    const size_t floats = upmix::Engine::arenaFloats(cfg);
    S.lanes = cfg.channelCount;
    S.n = upmix::Engine::frameLengthFor(h->sampleRate);
    S.mask = S.n - 1;
    S.fadeFrames = S.n;
    S.returnFrames = std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(N60_UPMIX_RETURN_SECONDS * h->sampleRate)));
    S.epoch = h->historyEpoch;
    S.seen = p[0];
    const Layout L = layoutOf(S.lanes, S.n, floats);
    S.ringOff = L.ring;
    S.scratchOff = L.scratch;
    uint32_t k = 0;
    for (uint32_t lane = 0; lane < 64 && k < S.lanes; ++lane) {
        if (((r.laneMask >> lane) & 1u) == 0) continue;
        S.lane[k] = lane;
        const uint32_t role = cfg.roles[k];
        if (role == N60_ROLE_FRONT_LEFT) S.frontL = k;
        if (role == N60_ROLE_FRONT_RIGHT) S.frontR = k;
        S.watch[k] = (role == N60_ROLE_FRONT_LEFT || role == N60_ROLE_FRONT_RIGHT) ? 0 : 1;
        ++k;
    }
    S.engine.init(cfg, reinterpret_cast<float *>(base + L.engine), floats);
    // The delay ring is exact zero after n frames, well inside the engine's own quiet tail; the fades mix zeros.
    S.idleTail = std::max(S.n, S.engine.quietTailFrames());
    S.rbStrength.store(S.engine.effectiveStrength(), std::memory_order_relaxed);
}

void run(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING {
    uint8_t *base = sharedState(h, r);
    Shared &S = *reinterpret_cast<Shared *>(base);
    const float *p = paramsOf(h, r);
    float *ring = reinterpret_cast<float *>(base + S.ringOff);
    float *scratch = reinterpret_cast<float *>(base + S.scratchOff);
    float *mix = scratch + size_t(S.lanes) * kRunFrames;
    if (S.epoch != h->historyEpoch) {
        S.epoch = h->historyEpoch;
        S.engine.reset();
        std::memset(ring, 0, sizeof(float) * size_t(S.lanes) * S.n);
    }
    if (p[0] != S.seen) {
        S.seen = p[0];
        S.engine.setStrength(p[0]);
    }
    float *io[kMaxLanes];
    uint32_t done = 0;
    while (done < frames) {
        const uint32_t c = std::min(kRunFrames, frames - done);
        // Detector, per sample so the result never depends on the callback sizes: hit[i] is 1 when any lane other than the
        // front pair is above -90 dBFS at frame i (NaN compares false).
        float *hit = mix;
        std::memset(hit, 0, sizeof(float) * c);
        for (uint32_t k = 0; k < S.lanes; ++k) {
            if (S.watch[k] == 0) continue;
            const float *x = lanes[S.lane[k]] + done;
            for (uint32_t i = 0; i < c; ++i) hit[i] = std::fabs(x[i]) > N60_UPMIX_PASS_THRESHOLD ? 1.0f : hit[i];
        }
        // Delay rings: the pass-through signal, every lane delayed by exactly the latency.
        for (uint32_t k = 0; k < S.lanes; ++k) {
            float *x = lanes[S.lane[k]] + done;
            float *rg = ring + size_t(k) * S.n;
            float *d = scratch + size_t(k) * kRunFrames;
            uint32_t at = S.ringPos;
            for (uint32_t i = 0; i < c; ++i) {
                d[i] = rg[at];
                rg[at] = x[i];
                at = (at + 1) & S.mask;
            }
            io[k] = x;
        }
        S.ringPos = (S.ringPos + c) & S.mask;
        // The engine always runs (reads the front pair, writes every mask lane), so a return to the upmix is seamless.
        S.engine.process(io[S.frontL], io[S.frontR], io, c);
        // Pass-through state and crossfade, per sample: mix[i] is 0 for the upmix, 1 for the delayed input. The fade lasts
        // the latency and starts at the detected input sample, so it is complete when that sample leaves the delay ring.
        const float inv = 1.0f / static_cast<float>(S.fadeFrames);
        bool allUpmix = true, allPass = true;
        for (uint32_t i = 0; i < c; ++i) {
            if (hit[i] != 0.0f) {
                S.silence = 0;
                if (S.target == 0) {
                    S.target = 1;
                    S.rbEngaged.fetch_add(1, std::memory_order_relaxed);
                }
            } else if (S.silence < S.returnFrames && ++S.silence == S.returnFrames) {
                S.target = 0;
            }
            if (S.target != 0) {
                if (S.mixPos < S.fadeFrames) ++S.mixPos;
            } else if (S.mixPos > 0) {
                --S.mixPos;
            }
            const float x = S.mixPos == S.fadeFrames ? 1.0f : static_cast<float>(S.mixPos) * inv;
            mix[i] = x;
            allUpmix = allUpmix && x == 0.0f;
            allPass = allPass && x == 1.0f;
        }
        // Fully upmixing keeps the engine output, fully passing through copies the delay exactly.
        if (allPass) {
            for (uint32_t k = 0; k < S.lanes; ++k) std::memcpy(io[k], scratch + size_t(k) * kRunFrames, sizeof(float) * c);
        } else if (!allUpmix) {
            // The front pair's upmix is its own input, so it crossfades linearly; on the other lanes the upmix (ambience
            // and decorrelated feeds) and the real content are uncorrelated, so they take a constant-power curve.
            float *gUp = mix + kRunFrames;
            float *gPass = gUp + kRunFrames;
            constexpr float kHalfPi = 1.57079632679489662f;
            for (uint32_t i = 0; i < c; ++i) {
                const float x = mix[i];
                gUp[i] = x >= 1.0f ? 0.0f : (x <= 0.0f ? 1.0f : std::cos(kHalfPi * x));
                gPass[i] = x >= 1.0f ? 1.0f : (x <= 0.0f ? 0.0f : std::sin(kHalfPi * x));
            }
            for (uint32_t k = 0; k < S.lanes; ++k) {
                float *y = io[k];
                const float *d = scratch + size_t(k) * kRunFrames;
                if (S.watch[k] != 0) {
                    for (uint32_t i = 0; i < c; ++i) {
                        const float x = mix[i];
                        y[i] = x >= 1.0f ? d[i] : (x <= 0.0f ? y[i] : gUp[i] * y[i] + gPass[i] * d[i]);
                    }
                } else {
                    for (uint32_t i = 0; i < c; ++i) {
                        const float x = mix[i];
                        y[i] = x >= 1.0f ? d[i] : (x <= 0.0f ? y[i] : y[i] + x * (d[i] - y[i]));
                    }
                }
            }
        }
        done += c;
    }
    S.rbState.store(stateOf(S), std::memory_order_relaxed);
    S.rbStrength.store(S.engine.effectiveStrength(), std::memory_order_relaxed);
    S.rbMix.store(static_cast<float>(S.mixPos) / static_cast<float>(S.fadeFrames), std::memory_order_relaxed);
}

uint32_t latency(double rate) N60_RT_NONBLOCKING { return upmix::Engine::frameLengthFor(rate); }

uint32_t historyFrames(double rate) N60_RT_NONBLOCKING { return upmix::Engine::settleFramesFor(rate); }

uint32_t idleTail(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    return reinterpret_cast<const Shared *>(bytes(h) + r.sharedOff)->idleTail;
}

void read(const SnapHeader *h, const StageRec &r, uint32_t &state, float &strength, float &passMix, uint32_t &latencyFrames,
          uint32_t &laneCount, uint64_t &engagements) {
    const Shared &S = *reinterpret_cast<const Shared *>(bytes(h) + r.sharedOff);
    state = S.rbState.load(std::memory_order_relaxed);
    strength = S.rbStrength.load(std::memory_order_relaxed);
    passMix = S.rbMix.load(std::memory_order_relaxed);
    latencyFrames = S.n;
    laneCount = S.lanes;
    engagements = S.rbEngaged.load(std::memory_order_relaxed);
}

}  // namespace n60::upmixstage
