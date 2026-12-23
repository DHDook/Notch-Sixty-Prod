// E21 S11: the host entry n60_host_process. See n60/host.h for the contract and the realtime notes.
// Standard library only, no Apple framework, no exceptions, no allocation.
#include "n60/host.h"

#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstring>

#include "platform/fpenv.hpp"
#include "platform/rt.hpp"

namespace {

constexpr uint32_t kGainTile = 128u;  // gains are computed in tiles so the scratch stays small on the stack
enum Counter : uint32_t { kBlocks, kFrames, kFaults, kDeadlineBlocks, kDeadlineOverruns };

inline void bump(n60_host *host, Counter c, uint64_t by) N60_RT_NONBLOCKING {
    std::atomic_ref<uint64_t>(host->counters[c]).fetch_add(by, std::memory_order_relaxed);
}

inline uint64_t load(const n60_host *host, Counter c) {
    return std::atomic_ref<uint64_t>(const_cast<uint64_t &>(host->counters[c])).load(std::memory_order_relaxed);
}

inline uint32_t floatBits(float v) {
    uint32_t b;
    std::memcpy(&b, &v, sizeof b);
    return b;
}

inline float bitsFloat(uint32_t b) {
    float v;
    std::memcpy(&v, &b, sizeof v);
    return v;
}

// Gain, then meter, over `frames` frames of the first `lanes` lanes of one chunk.
void applyGainAndMeter(const n60_host_block *block, float *const *out, uint32_t frames) N60_RT_NONBLOCKING {
    n60_host_gain *gain = block->gain;
    const uint32_t gainLanes = block->outputLanes;
    if (gain != nullptr && gainLanes > 0u) {
        float gains[kGainTile];
        for (uint32_t tile = 0; tile < frames; tile += kGainTile) {
            const uint32_t tn = frames - tile < kGainTile ? frames - tile : kGainTile;
            for (uint32_t i = 0; i < tn; ++i) {
                const float transitionGain = gain->transition != nullptr ? n60_host_ramp_next(gain->transition) : 1.0f;
                const float master = gain->masterRamp != nullptr ? n60_host_ramp_next(gain->masterRamp) : gain->master;
                const float startup = gain->startup != nullptr ? n60_host_fade_gain(gain->startup, master) : master;
                gains[i] = startup * transitionGain * gain->underrunFade;
                if (gain->underrunFadeOut != 0u) {
                    gain->underrunFade -= gain->underrunFadeStep;
                    if (gain->underrunFade < 0.0f) gain->underrunFade = 0.0f;
                }
            }
            for (uint32_t lane = 0; lane < gainLanes; ++lane) {
                float *p = out[lane] + tile;
                for (uint32_t i = 0; i < tn; ++i) p[i] = p[i] * gains[i];
            }
        }
    }
    n60_host_meter *meter = block->meter;
    if (meter != nullptr) {
        const uint32_t lanes = meter->lanes < gainLanes ? meter->lanes : gainLanes;
        for (uint32_t lane = 0; lane < lanes && lane < N60_HOST_METER_LANES; ++lane) {
            const float *p = out[lane];
            float peak = meter->peak[lane];
            double sum = meter->squareSum[lane];
            uint64_t over = meter->overRange[lane];
            for (uint32_t i = 0; i < frames; ++i) {
                const float a = std::fabs(p[i]);
                if (a > peak) peak = a;
                sum += static_cast<double>(p[i]) * static_cast<double>(p[i]);
                if (a > 1.0f) over += 1u;
            }
            meter->peak[lane] = peak;
            meter->squareSum[lane] = sum;
            meter->overRange[lane] = over;
        }
    }
}

}  // namespace

extern "C" {

float n60_host_ramp_next(n60_host_ramp *ramp) N60_HOST_EFFECTS {
    if (ramp->remainingFrames == 0 || ramp->totalFrames == 0) return ramp->currentGain;
    const uint32_t completed = ramp->totalFrames - ramp->remainingFrames + 1;
    const float mix = static_cast<float>(completed) / static_cast<float>(ramp->totalFrames);
    ramp->currentGain = ramp->startGain + (ramp->targetGain - ramp->startGain) * mix;
    ramp->remainingFrames -= 1;
    if (ramp->remainingFrames == 0) ramp->currentGain = ramp->targetGain;
    return ramp->currentGain;
}

uint32_t n60_host_gain_ramp_frames(double sampleRate) N60_HOST_EFFECTS {
    const double frames = sampleRate * N60_HOST_GAIN_RAMP_SECONDS + 0.5;
    if (!(frames >= 1.0)) return 1u;  // also NaN
    return frames >= 4294967295.0 ? 4294967295u : static_cast<uint32_t>(frames);
}

void n60_host_ramp_set(n60_host_ramp *ramp, float gain) N60_HOST_EFFECTS {
    ramp->currentGain = ramp->startGain = ramp->targetGain = gain;
    ramp->totalFrames = 0u;
    ramp->remainingFrames = 0u;
}

void n60_host_ramp_follow(n60_host_ramp *ramp, float target, uint32_t frames) N60_HOST_EFFECTS {
    if (target == ramp->targetGain) return;
    ramp->startGain = ramp->currentGain;
    ramp->targetGain = target;
    ramp->totalFrames = frames;
    ramp->remainingFrames = frames;
    if (frames == 0u) ramp->currentGain = target;
}

float n60_host_fade_gain(n60_host_fade *fade, float masterGain) N60_HOST_EFFECTS {
    if (fade->remainingFrames == 0 || fade->totalFrames == 0) return masterGain;
    const uint32_t completed = fade->totalFrames - fade->remainingFrames + 1;
    const float ramp = static_cast<float>(completed) / static_cast<float>(fade->totalFrames);
    fade->remainingFrames -= 1;
    return masterGain * ramp;
}

n60_status n60_host_init(n60_host *host, double sampleRate, uint32_t maxFrames) {
    if (host == nullptr || maxFrames == 0u || !(sampleRate > 0.0)) return N60_STATUS_BAD_ARGUMENT;
    *host = n60_host{};
    host->maxFrames = maxFrames;
    host->sampleRate = sampleRate;
    return N60_STATUS_OK;
}

n60_status n60_host_process(n60_host *host, n60_graph *graph, const n60_host_block *block) N60_HOST_EFFECTS {
    if (host == nullptr || graph == nullptr || block == nullptr || block->in == nullptr || block->out == nullptr ||
        block->structSize < sizeof(n60_host_block)) {
        return N60_STATUS_BAD_ARGUMENT;
    }
    if (block->lanes == 0u || block->lanes > N60_HOST_MAX_LANES || block->outputLanes > block->lanes) {
        return N60_STATUS_BAD_ARGUMENT;
    }
    for (uint32_t c = 0; c < block->lanes; ++c) {
        if (block->in[c] == nullptr || block->out[c] == nullptr) return N60_STATUS_BAD_ARGUMENT;
    }
    const float *inLanes[N60_HOST_MAX_LANES];
    float *outLanes[N60_HOST_MAX_LANES];
    bump(host, kBlocks, 1u);
    bump(host, kFrames, block->frames);
    for (uint32_t start = 0; start < block->frames;) {
        uint32_t frames = block->frames - start;
        if (frames > host->maxFrames) frames = host->maxFrames;
        for (uint32_t c = 0; c < block->lanes; ++c) {
            inLanes[c] = block->in[c] + start;
            outLanes[c] = block->out[c] + start;
        }
        n60_host_chunk chunk;
        chunk.in = inLanes;
        chunk.out = outLanes;
        chunk.start = start;
        chunk.frames = frames;
        chunk.timing = block->timing;
        if ((block->timing.flags & N60_HOST_TIME_SAMPLE_VALID) != 0u) {
            chunk.timing.sampleTime = block->timing.sampleTime + static_cast<double>(start);
        }
        if (block->chunkBegin != nullptr) {
            N60_RT_TRUST_BEGIN  // a host hook, documented in host.h to obey the realtime rules
            block->chunkBegin(block->context, &chunk);
            N60_RT_TRUST_END
        }
        // On a graph error the chunk is silence, never a splice of stale state.
        if (n60_graph_process(graph, inLanes, outLanes, frames) != N60_STATUS_OK) {
            for (uint32_t lane = 0; lane < block->outputLanes; ++lane) {
                std::memset(outLanes[lane], 0, static_cast<size_t>(frames) * sizeof(float));
            }
            bump(host, kFaults, 1u);
        }
        if (block->chunkTap != nullptr) {
            N60_RT_TRUST_BEGIN  // a host hook, documented in host.h to obey the realtime rules
            block->chunkTap(block->context, &chunk);
            N60_RT_TRUST_END
        }
        applyGainAndMeter(block, outLanes, frames);
        start += frames;
    }
    return N60_STATUS_OK;
}

void n60_host_account_deadline(n60_host *host, uint32_t frames, uint64_t elapsedNs) N60_HOST_EFFECTS {
    if (host == nullptr || frames == 0u) return;
    const double periodNs = static_cast<double>(frames) * 1.0e9 / host->sampleRate;
    const float load = static_cast<float>(static_cast<double>(elapsedNs) / periodNs);
    bump(host, kDeadlineBlocks, 1u);
    if (static_cast<double>(elapsedNs) > periodNs) bump(host, kDeadlineOverruns, 1u);
    // Single writer (the realtime thread), so a load-compare-store is enough; readers see a whole float.
    std::atomic_ref<uint32_t> worst(host->worstLoadBits);
    if (load > bitsFloat(worst.load(std::memory_order_relaxed))) worst.store(floatBits(load), std::memory_order_relaxed);
}

void n60_host_read_stats(const n60_host *host, n60_host_stats *out) {
    if (out == nullptr) return;
    *out = n60_host_stats{};
    if (host == nullptr) return;
    out->blocks = load(host, kBlocks);
    out->frames = load(host, kFrames);
    out->graphFaults = load(host, kFaults);
    out->deadlineBlocks = load(host, kDeadlineBlocks);
    out->deadlineOverruns = load(host, kDeadlineOverruns);
    out->worstLoad = bitsFloat(std::atomic_ref<uint32_t>(const_cast<uint32_t &>(host->worstLoadBits))
                                   .load(std::memory_order_relaxed));
}

// E23 (E20 G9): the callback floating-point scope; one implementation, platform/fpenv.hpp.
uint64_t n60_host_fp_enter(void) N60_HOST_EFFECTS {
    const uint64_t saved = n60::fpenvRead();
    const uint64_t want = saved | n60::fpenvFlushMask();
    if (want != saved) n60::fpenvWrite(want);
    return saved;
}

void n60_host_fp_leave(uint64_t saved) N60_HOST_EFFECTS {
    n60::fpenvWrite(saved);
}

}  // extern "C"
