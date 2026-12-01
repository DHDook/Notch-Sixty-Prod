// E23 S5a: idle render path tables (see idle.hpp).
#include "idle.hpp"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstring>

#include "stages_dsp.hpp"
#include "stages_generator.hpp"
#include "stages_matrix.hpp"
#include "stages_mimo.hpp"

namespace n60 {
namespace {

constexpr double kLn2To24 = 16.635532333438686;  // ln(2^24): decay to 2^-24 of full scale
constexpr double kFullReduction = 27.6;           // time constants for 96 dB of gain reduction to fall to within 2^-24 of rest
constexpr double kMaxSeconds = 600.0;
// Stages with a recursive memory whose time constant the parameters do not fix cheaply. The 0.5 Hz DC blocker is
// ln(2^24) / (2 pi 0.5) = 5.3 s at every rate; crossover and shelf corners stay above it. These are bounds, checked by
// test_idle at the stage kinds it exercises.
constexpr double kLongSeconds = 6.0;
constexpr double kDynamicsSeconds = 3.0;
// Program-dependent release stretches the set release by an unbounded-in-principle factor; 10x is the conservative bound
// used here (a longer tail only delays entry, never breaks the wake bound).
constexpr double kProgramReleaseFactor = 10.0;

uint32_t secondsToFrames(double seconds, double rate) {
    return static_cast<uint32_t>(std::min(std::max(seconds, 0.0), kMaxSeconds) * rate + 0.5);
}

uint32_t peqTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    double worst = 0.0;
    for (uint32_t k = 0; k + 3 < r.paramCount; k += 4) {
        // Types 9 and 10 carry an arbitrary numerator and denominator pair, so p[k + 1] is not a pole frequency: bound them
        // by the slowest pole a section may have (the 0.5 Hz DC blocker, below every filter corner).
        const int type = static_cast<int>(p[k]);
        const double f = (type == 9 || type == 10) ? 0.5 : std::max(static_cast<double>(p[k + 1]), 1e-3);
        const double q = std::max(static_cast<double>(p[k + 3]), 0.01);
        const double w0 = 2.0 * 3.14159265358979323846 * f / h->sampleRate;  // rad per frame
        // Analogue prototype pole: complex pair decays at w0 / (2Q); real poles at the slower root.
        const double k2 = 1.0 / (2.0 * q);
        const double rate = q >= 0.5 ? w0 * k2 : w0 * (k2 - std::sqrt(std::max(k2 * k2 - 1.0, 0.0)));
        if (rate > 0.0) worst = std::max(worst, kLn2To24 / rate);
    }
    return static_cast<uint32_t>(std::min(2.0 * worst + 64.0, kMaxSeconds * h->sampleRate));  // 2x: warping and matched designs
}

uint32_t releaseTail(const SnapHeader *h, double releaseMs, uint32_t lookahead) {
    return std::min(lookahead + secondsToFrames(kFullReduction * releaseMs * 1e-3, h->sampleRate), secondsToFrames(kMaxSeconds, h->sampleRate));
}

}  // namespace

IdleClass idleClassOf(uint32_t kind) N60_RT_NONBLOCKING {
    switch (kind) {
        case N60_STAGE_METER_IN:
        case N60_STAGE_METER_OUT:  // FINAL_METER runs as METER_OUT
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN:
        case N60_STAGE_THERMAL_LIMIT: return IdleClass::Keep;
        case N60_STAGE_GENERATOR:  // PROBE_FEED runs as the generator
        case N60_STAGE_ANC_INJECT:
        case N60_STAGE_ANC_CAPTURE:
        case N60_STAGE_ANC_GUARD:
        case N60_STAGE_MIMO:
        case N60_STAGE_MIMO_ROUTED:
        case N60_STAGE_EXTERNAL: return IdleClass::Blocker;
        case N60_STAGE_SANITISE:  // FINAL_SANITISE runs as SANITISE
        case N60_STAGE_GAIN:      // OUTPUT_GAIN runs as GAIN
        case N60_STAGE_MS_ENCODE:
        case N60_STAGE_MS_DECODE:
        case N60_STAGE_MUTE:
        case N60_STAGE_DITHER:
        case N60_STAGE_DELAY:  // LANE_DELAY runs as DELAY
        case N60_STAGE_PEQ:
        case N60_STAGE_DYN_EQ:
        case N60_STAGE_FIR:  // ROOM_FIR, SPEAKER_IR and DRIVER_FIR run as FIR
        case N60_STAGE_COMPRESSOR:  // CORE_DYNAMICS runs as the compressor
        case N60_STAGE_EXPANDER:
        case N60_STAGE_BASS_MGMT:
        case N60_STAGE_CLEANUP:
        case N60_STAGE_AMBIENT:
        case N60_STAGE_PROTECTION: return IdleClass::Safe;
        default: return IdleClass::Unaudited;
    }
}

uint32_t idleStageTail(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    const float *p = paramsOf(h, r);
    switch (r.kind) {
        case N60_STAGE_FIR: return r.paramCount + dspLatency(h, r) + 2 * N60_FIR_PARTITION_FRAMES;  // taps + latency + partition
        case N60_STAGE_DELAY: return r.capacity + secondsToFrames(0.005, h->sampleRate);  // frames in use (<= capacity) + 5 ms crossfade
        case N60_STAGE_PEQ: return peqTail(h, r);
        case N60_STAGE_COMPRESSOR: {
            // Release (times a bound for program-dependent release), the slower of attack and release for the feedback
            // topology, the RMS window and the lookahead.
            const double rel = r.paramCount > 4 ? p[4] : 0.0;
            const double atk = r.paramCount > 3 ? p[3] : 0.0;
            const bool prog = r.paramCount > 7 && p[7] >= 0.5f;
            double ms = (prog ? kProgramReleaseFactor : 1.0) * rel;
            if (r.paramCount > 6 && p[6] >= 0.5f) ms = std::max(ms, atk);
            const double window = (r.paramCount > 13 && p[12] >= 0.5f) ? p[13] : 0.0;
            return releaseTail(h, ms, r.paramCount >= 15 ? static_cast<uint32_t>(p[14]) : 0u) + secondsToFrames(window * 1e-3, h->sampleRate);
        }
        case N60_STAGE_EXPANDER: {
            // Opening and closing speeds can swap ([14]), so take the slower of attack and release, plus hold and the RMS window.
            const double rel = r.paramCount > 4 ? std::max(p[3], p[4]) : 0.0;
            const double hold = r.paramCount > 6 ? p[6] : 0.0;
            const double window = (r.paramCount > 9 && p[8] >= 0.5f) ? p[9] : 0.0;
            return releaseTail(h, rel, r.paramCount >= 14 ? static_cast<uint32_t>(p[13]) : 0u) + secondsToFrames((hold + window) * 1e-3, h->sampleRate);
        }
        case N60_STAGE_AMBIENT: {
            // Derived from the parts that are on: match release [5] s, leveler release [23] ms; a part that is off adds
            // nothing beyond the 6 s floor shared with the other slow stages.
            double seconds = kLongSeconds;
            if (r.paramCount > 5 && p[0] >= 0.5f) seconds = std::max(seconds, kLn2To24 * p[5]);
            if (r.paramCount > 23 && p[14] >= 0.5f) seconds = std::max(seconds, kLn2To24 * p[23] * 1e-3);
            return secondsToFrames(seconds, h->sampleRate);
        }
        case N60_STAGE_DYN_EQ:
        case N60_STAGE_BASS_MGMT:
        case N60_STAGE_CLEANUP: return secondsToFrames(kLongSeconds, h->sampleRate);
        case N60_STAGE_PROTECTION: return secondsToFrames(kDynamicsSeconds, h->sampleRate);
        default: return 0;  // memoryless (gain, M/S, mute, dither, sanitise) and the keep-running and blocker classes
    }
}

void idleComputeTails(SnapHeader *h) N60_RT_NONBLOCKING {
    StageRec *table = stages(h);
    uint64_t structural = 0;
    uint32_t recursive = 0;
    float entry = kIdleEntryPeak;
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        StageRec &r = table[i];
        r.tailFrames = idleClassOf(r.kind) == IdleClass::Safe ? idleStageTail(h, r) : 0u;
        switch (r.kind) {
            case N60_STAGE_FIR:
            case N60_STAGE_DELAY: structural += r.tailFrames; break;
            default: recursive = std::max(recursive, r.tailFrames); break;
        }
        if (r.kind == N60_STAGE_DITHER && r.paramCount >= 1) {
            entry = std::max(entry, std::ldexp(2.0f, 1 - static_cast<int>(paramsOf(h, r)[0])));  // TPDF peaks reach two steps of 2^-(bits-1)
        }
    }
    // Memory that decays by feedback (filters, envelopes) overlaps in a cascade, so the slowest bounds them all; the factor
    // 2 covers the cascade's t * exp(-t / tau) shape. Delay lines and FIRs fill in series and add.
    const uint64_t total = structural + 2ull * recursive;
    h->idleTailFrames = static_cast<uint32_t>(std::min<uint64_t>(total, 0xffffffffu));
    h->idleEntryPeak = entry;
}

uint32_t idleBlockers(const SnapHeader *h) N60_RT_NONBLOCKING {
    uint32_t bits = 0;
    const StageRec *table = stages(h);
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        const StageRec &r = table[i];
        switch (idleClassOf(r.kind)) {
            case IdleClass::Safe:
            case IdleClass::Keep: break;
            case IdleClass::Unaudited: bits |= N60_IDLE_BLOCK_UNAUDITED; break;
            case IdleClass::Blocker:
                switch (r.kind) {
                    case N60_STAGE_GENERATOR:
                        if (generatorIdleBlocked(h, r)) bits |= N60_IDLE_BLOCK_GENERATOR;
                        break;
                    case N60_STAGE_ANC_INJECT:
                        if (r.paramCount > 1 && paramsOf(h, r)[1] != 0.0f) bits |= N60_IDLE_BLOCK_ANC;
                        break;
                    case N60_STAGE_ANC_CAPTURE:
                        if (r.paramCount > 0 && paramsOf(h, r)[0] != 0.0f) bits |= N60_IDLE_BLOCK_ANC;
                        break;
                    case N60_STAGE_ANC_GUARD: bits |= N60_IDLE_BLOCK_ANC; break;
                    case N60_STAGE_MIMO:
                    case N60_STAGE_MIMO_ROUTED:
                        if (mimoIdleBlocked(h, r)) bits |= N60_IDLE_BLOCK_MIMO;
                        break;
                    default:  // EXTERNAL
                        if (h->external != nullptr && h->external->fn.load(std::memory_order_acquire) != nullptr) bits |= N60_IDLE_BLOCK_EXTERNAL;
                        break;
                }
                break;
        }
    }
    return bits;
}

bool idleInputSilent(const float *const *in, uint32_t channels, uint32_t frames) N60_RT_NONBLOCKING {
    constexpr uint32_t kChunk = 256;
    for (uint32_t c = 0; c < channels; ++c) {
        const float *x = in[c];
        for (uint32_t start = 0; start < frames; start += kChunk) {
            const uint32_t n = std::min(kChunk, frames - start);
            uint32_t acc = 0;
            for (uint32_t i = 0; i < n; ++i) acc |= std::bit_cast<uint32_t>(x[start + i]) & 0x7fffffffu;
            if (acc != 0) return false;  // early exit: music is rejected after 256 samples
        }
    }
    return true;
}

bool idleAtOrBelow(const float *const *lanes, uint32_t channels, uint32_t frames, float bound) N60_RT_NONBLOCKING {
    uint32_t bad = 0;
    for (uint32_t c = 0; c < channels; ++c) {
        const float *x = lanes[c];
        for (uint32_t i = 0; i < frames; ++i) bad |= std::fabs(x[i]) <= bound ? 0u : 1u;  // NaN fails the test
    }
    return bad == 0;
}

}  // namespace n60
