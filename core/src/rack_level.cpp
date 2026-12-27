// E33 G118: see include/n60/rack_level.h.
#include "n60/rack_level.h"

#include "n60/measure.h"
#include "platform/rt.hpp"
#include "n60/rt_attributes.h"

#include <atomic>
#include <cmath>
#include <new>

namespace {
constexpr double kMaximumRate = 768000.0;
constexpr double kAbsoluteGateLufs = -70.0;
constexpr double kRelativeGateLu = -10.0;
constexpr uint32_t kWindowBlocks = 4; // 400 ms

struct Side {
    double state[N60_RACK_LEVEL_MAX_CHANNELS][4];
    double blocks[N60_RACK_LEVEL_BLOCKS];
    double sum;
    uint64_t skip;   // frames still to pass before counting (the rack's latency, output side)
    uint32_t filled; // frames in the current block
    uint32_t block;  // blocks finished
};

double loudness(double power) { return -0.691 + 10.0 * std::log10(power); }
} // namespace

struct n60_rack_level_tap {
    uint32_t channels = 0;
    uint32_t blockFrames = 0;
    uint64_t latency = 0;
    double weights[N60_RACK_LEVEL_MAX_CHANNELS] = {};
    double shelf[5] = {};
    double highPass[5] = {};
    std::atomic<uint32_t> requested{0};
    std::atomic<uint32_t> done{0};
    // Render-owned while requested != done; read by the control thread only after done == requested.
    uint32_t current = 0;
    bool notFinite = false;
    bool interrupted = false;
    Side input = {};
    Side output = {};
};

namespace {
void reset(Side &side, uint64_t skip) N60_RT_NONBLOCKING {
    for (auto &channel : side.state)
        for (double &value : channel) value = 0.0;
    for (double &block : side.blocks) block = 0.0;
    side.sum = 0.0;
    side.skip = skip;
    side.filled = 0;
    side.block = 0;
}

// True while a measurement is running; starts the one the control thread asked for.
bool begin(n60_rack_level_tap &tap) N60_RT_NONBLOCKING {
    const uint32_t requested = tap.requested.load(std::memory_order_acquire);
    if (requested == tap.done.load(std::memory_order_relaxed)) return false;
    if (requested != tap.current) {
        tap.current = requested;
        tap.notFinite = false;
        tap.interrupted = false;
        reset(tap.input, 0);
        reset(tap.output, tap.latency);
    }
    return true;
}

// Direct form I transposed: the filter runs over every sample, counted or not.
inline double biquad(const double *c, double *s, double x) N60_RT_NONBLOCKING {
    const double y = c[0] * x + s[0];
    s[0] = c[1] * x - c[3] * y + s[1];
    s[1] = c[2] * x - c[4] * y;
    return y;
}

void feed(n60_rack_level_tap &tap, Side &side, const float *samples, uint32_t frames) N60_RT_NONBLOCKING {
    for (uint32_t frame = 0; frame < frames && side.block < N60_RACK_LEVEL_BLOCKS; ++frame) {
        double power = 0.0;
        for (uint32_t c = 0; c < tap.channels; ++c) {
            double x = samples[static_cast<size_t>(frame) * tap.channels + c];
            if (!std::isfinite(x)) {
                tap.notFinite = true;
                x = 0.0;
            }
            const double y = biquad(tap.highPass, side.state[c] + 2, biquad(tap.shelf, side.state[c], x));
            power += tap.weights[c] * y * y;
        }
        if (side.skip > 0) {
            --side.skip;
            continue;
        }
        side.sum += power;
        if (++side.filled == tap.blockFrames) {
            side.blocks[side.block++] = side.sum / tap.blockFrames;
            side.sum = 0.0;
            side.filled = 0;
        }
    }
}

double window(const double *blocks, uint32_t first) {
    double sum = 0.0;
    for (uint32_t i = 0; i < kWindowBlocks; ++i) sum += blocks[first + i];
    return sum / kWindowBlocks;
}
} // namespace

n60_rack_level_tap *n60_rack_level_tap_create(double sampleRate, uint32_t channelCount, const double *weights,
                                              uint64_t latencyFrames) {
    if (!std::isfinite(sampleRate) || !(sampleRate >= 1000.0) || sampleRate > kMaximumRate || channelCount == 0 ||
        channelCount > N60_RACK_LEVEL_MAX_CHANNELS)
        return nullptr;
    auto *tap = new (std::nothrow) n60_rack_level_tap();
    if (tap == nullptr) return nullptr;
    tap->channels = channelCount;
    tap->blockFrames = static_cast<uint32_t>(std::lround(sampleRate * 0.1));
    tap->latency = latencyFrames;
    for (uint32_t c = 0; c < channelCount; ++c) {
        const double weight = weights == nullptr ? 1.0 : weights[c];
        if (!std::isfinite(weight) || weight < 0.0) {
            delete tap;
            return nullptr;
        }
        tap->weights[c] = weight;
    }
    if (n60_measure_kweighting_design(sampleRate, tap->shelf, tap->highPass) != N60_MEASURE_OK ||
        !tap->requested.is_lock_free()) {
        delete tap;
        return nullptr;
    }
    return tap;
}

void n60_rack_level_tap_destroy(n60_rack_level_tap *tap) { delete tap; }

void n60_rack_level_tap_arm(n60_rack_level_tap *tap) {
    if (tap == nullptr) return;
    tap->requested.store(tap->requested.load(std::memory_order_relaxed) + 1, std::memory_order_release);
}

int32_t n60_rack_level_tap_read(const n60_rack_level_tap *tap, double *inputPower, double *outputPower) {
    if (inputPower != nullptr) *inputPower = 0.0;
    if (outputPower != nullptr) *outputPower = 0.0;
    if (tap == nullptr) return N60_RACK_LEVEL_IDLE;
    const uint32_t requested = tap->requested.load(std::memory_order_relaxed);
    if (requested == 0) return N60_RACK_LEVEL_IDLE;
    if (tap->done.load(std::memory_order_acquire) != requested) return N60_RACK_LEVEL_MEASURING;
    if (tap->interrupted) return N60_RACK_LEVEL_INTERRUPTED;
    if (tap->notFinite) return N60_RACK_LEVEL_NOT_FINITE;

    // Block 0 holds the filters' start and is left out.
    constexpr uint32_t first = 1, last = N60_RACK_LEVEL_BLOCKS - kWindowBlocks;
    double sum = 0.0;
    uint32_t count = 0;
    for (uint32_t i = first; i <= last; ++i) {
        const double power = window(tap->input.blocks, i);
        if (power > 0.0 && loudness(power) > kAbsoluteGateLufs) {
            sum += power;
            ++count;
        }
    }
    if (count == 0) return N60_RACK_LEVEL_TOO_QUIET;
    const double threshold = std::fmax(kAbsoluteGateLufs, loudness(sum / count) + kRelativeGateLu);
    double input = 0.0, output = 0.0;
    count = 0;
    for (uint32_t i = first; i <= last; ++i) {
        const double power = window(tap->input.blocks, i);
        if (power > 0.0 && loudness(power) > threshold) {
            input += power;
            output += window(tap->output.blocks, i);
            ++count;
        }
    }
    if (count < N60_RACK_LEVEL_MIN_WINDOWS) return N60_RACK_LEVEL_TOO_QUIET;
    input /= count;
    output /= count;
    if (!std::isfinite(output)) return N60_RACK_LEVEL_NOT_FINITE;
    if (!(output > 0.0) || !(loudness(output) > kAbsoluteGateLufs) ||
        std::fabs(10.0 * std::log10(output / input)) > N60_RACK_LEVEL_MAX_DIFFERENCE_DB)
        return N60_RACK_LEVEL_IMPLAUSIBLE;
    if (inputPower != nullptr) *inputPower = input;
    if (outputPower != nullptr) *outputPower = output;
    return N60_RACK_LEVEL_READY;
}

N60_RT_NONBLOCKING_C void n60_rack_level_tap_input(n60_rack_level_tap *tap, const float *interleaved,
                                                   uint32_t frames) {
    if (tap == nullptr || interleaved == nullptr || !begin(*tap)) return;
    feed(*tap, tap->input, interleaved, frames);
}

N60_RT_NONBLOCKING_C void n60_rack_level_tap_output(n60_rack_level_tap *tap, const float *interleaved,
                                                    uint32_t frames) {
    // Only the input starts a measurement, so one armed between the two calls of a buffer does not count its output.
    // The request is loaded once: a second load could see a newer arm than the first.
    if (tap == nullptr || interleaved == nullptr) return;
    const uint32_t requested = tap->requested.load(std::memory_order_acquire);
    if (requested != tap->current || requested == tap->done.load(std::memory_order_relaxed)) return;
    feed(*tap, tap->output, interleaved, frames);
    if (tap->output.block >= N60_RACK_LEVEL_BLOCKS && tap->input.block >= N60_RACK_LEVEL_BLOCKS)
        tap->done.store(tap->current, std::memory_order_release);
}

N60_RT_NONBLOCKING_C void n60_rack_level_tap_interrupt(n60_rack_level_tap *tap) {
    if (tap == nullptr || !begin(*tap)) return;
    tap->interrupted = true;
    tap->done.store(tap->current, std::memory_order_release);
}
