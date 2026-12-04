// E37 S4a: the offset probe player (n60/clock.h section 6).
//
// The signal is always the offset chirp the core generates (n60_measure_offset_chirp_defaults), never a caller's: the probe
// bypasses crossovers and limiters, so its band and level are fixed here (Q13).
//
// Realtime (AGENTS.md section 4). Allocation: create only (nothrow). Render: no allocation, no lock,
// no system call. Synchronisation: the control plane writes three atomics (packed targets, a cue counter, a clear
// counter); render, on the master thread, is the only writer of the playback state and the published counters. Latency:
// none. Rates: any (the signal is supplied at the master rate). Channels: any target below the block's channel count.
// Reset: clear (next render).
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <new>

#include "n60/clock.h"
#include "n60/measure.h"
#include "n60/nothrow_array.hpp"

struct n60_clock_probe {
    n60::NothrowArray<float> signal;
    uint32_t frames = 0;
    // Control plane to master thread.
    std::atomic<uint64_t> targets{~0ull};
    std::atomic<uint64_t> cues{0};
    std::atomic<uint64_t> clears{0};
    // Master-thread state.
    uint64_t started = 0;   // cues taken (started or dropped by a clear)
    uint64_t seenClears = 0;
    uint32_t pos = 0;
    uint32_t chA = N60_CLOCK_PROBE_NONE, chB = N60_CLOCK_PROBE_NONE;
    bool playing = false;
    // Published.
    std::atomic<uint64_t> played{0};
    std::atomic<uint32_t> pPlaying{0};
};

extern "C" {

n60_clock_probe *n60_clock_probe_create(double masterRate) {
    // Only the offset chirp is ever played (Q13): the band and the level are fixed here, not by the caller.
    if (!std::isfinite(masterRate) || masterRate < 40000.0 || masterRate > 768000.0) return nullptr;
    n60_measure_chirp_params params;
    n60_measure_offset_chirp_defaults(masterRate, &params);
    uint64_t frames = 0;
    if (n60_measure_chirp_length(&params, &frames) != N60_MEASURE_OK || frames == 0 || frames > N60_CLOCK_PROBE_MAX_FRAMES)
        return nullptr;
    auto *p = new (std::nothrow) n60_clock_probe();
    if (p == nullptr) return nullptr;
    uint64_t written = 0;
    if (!p->signal.allocate(static_cast<size_t>(frames)) ||
        n60_measure_chirp_generate(&params, p->signal.data(), frames, &written) != N60_MEASURE_OK || written != frames) {
        delete p;
        return nullptr;
    }
    p->frames = static_cast<uint32_t>(frames);
    return p;
}

uint32_t n60_clock_probe_frames(const n60_clock_probe *p) { return p ? p->frames : 0u; }

void n60_clock_probe_destroy(n60_clock_probe *p) { delete p; }

void n60_clock_probe_set_targets(n60_clock_probe *p, uint32_t channelA, uint32_t channelB) {
    if (p != nullptr)
        p->targets.store((static_cast<uint64_t>(channelA) << 32) | channelB, std::memory_order_release);
}

void n60_clock_probe_cue(n60_clock_probe *p) {
    if (p != nullptr) p->cues.fetch_add(1, std::memory_order_acq_rel);
}

void n60_clock_probe_clear(n60_clock_probe *p) {
    if (p != nullptr) p->clears.fetch_add(1, std::memory_order_acq_rel);
}

void n60_clock_probe_render(n60_clock_probe *p, float *block, uint32_t channels, uint32_t frames) {
    if (p == nullptr || block == nullptr || channels == 0 || frames == 0) return;
    const uint64_t clears = p->clears.load(std::memory_order_acquire);
    if (clears != p->seenClears) {
        // Read the cue count after the clear count: every cue posted before the clear is dropped.
        p->seenClears = clears;
        p->started = p->cues.load(std::memory_order_acquire);
        p->playing = false;
    }
    if (!p->playing) {
        if (p->cues.load(std::memory_order_acquire) == p->started) {
            p->pPlaying.store(0, std::memory_order_relaxed);
            return;
        }
        // A new playback starts at this block's first frame.
        ++p->started;
        const uint64_t t = p->targets.load(std::memory_order_acquire);
        p->chA = static_cast<uint32_t>(t >> 32);
        p->chB = static_cast<uint32_t>(t & 0xFFFFFFFFu);
        p->pos = 0;
        p->playing = true;
    }
    const uint32_t n = (p->frames - p->pos) < frames ? (p->frames - p->pos) : frames;
    const float *src = p->signal.data() + p->pos;
    if (p->chA < channels) {
        for (uint32_t f = 0; f < n; ++f) block[static_cast<size_t>(f) * channels + p->chA] = src[f];
    }
    if (p->chB < channels && p->chB != p->chA) {
        for (uint32_t f = 0; f < n; ++f) block[static_cast<size_t>(f) * channels + p->chB] = src[f];
    }
    p->pos += n;
    if (p->pos >= p->frames) {
        p->playing = false;
        p->played.fetch_add(1, std::memory_order_release);
    }
    p->pPlaying.store(p->playing ? 1u : 0u, std::memory_order_relaxed);
}

void n60_clock_probe_status_get(const n60_clock_probe *p, n60_clock_probe_status *out) {
    if (out == nullptr) return;
    *out = n60_clock_probe_status{};
    if (p == nullptr) return;
    out->cues = p->cues.load(std::memory_order_relaxed);
    out->played = p->played.load(std::memory_order_acquire);
    out->playing = p->pPlaying.load(std::memory_order_relaxed);
}

}  // extern "C"
