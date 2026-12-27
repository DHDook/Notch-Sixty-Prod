// E33 G118: the plug-in rack's level tap (n60/rack_level.h) and the exchange's trim ramp (n60/block_meter.h), at the
// eight standard rates.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <vector>

#include "n60/block_meter.h"
#include "n60/rack_level.h"

static int failures = 0;
#define CHECK(cond, ...)                                              \
    do {                                                              \
        if (!(cond)) {                                                \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            std::fprintf(stderr, __VA_ARGS__);                        \
            std::fprintf(stderr, "\n");                               \
            ++failures;                                               \
        }                                                             \
    } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

struct Result {
    int32_t status;
    double input, output;
};

// A stereo stage with `gain` and `latency` frames of delay, fed in 511-frame buffers until the tap finishes (or for
// `seconds`). `source(i)` is the input sample of frame i, the same on both channels.
template <typename Source>
static Result measure(double rate, double gain, uint32_t latency, Source source, double seconds = 4.5,
                      int interruptAtBuffer = -1) {
    n60_rack_level_tap *tap = n60_rack_level_tap_create(rate, 2, nullptr, latency);
    CHECK(tap != nullptr, "create at %.0f", rate);
    CHECK(n60_rack_level_tap_read(tap, nullptr, nullptr) == N60_RACK_LEVEL_IDLE, "idle before arming");
    n60_rack_level_tap_arm(tap);
    constexpr uint32_t frames = 511;
    std::vector<float> in(2 * frames), out(2 * frames), delay(latency, 0.0f);
    size_t delayAt = 0;
    const uint64_t total = static_cast<uint64_t>(seconds * rate) + latency;
    uint64_t at = 0;
    for (int buffer = 0; at < total; ++buffer, at += frames) {
        for (uint32_t f = 0; f < frames; ++f) {
            const float x = source(at + f);
            in[2 * f] = in[2 * f + 1] = x;
            float y = x;
            if (latency > 0) {
                y = delay[delayAt];
                delay[delayAt] = x;
                delayAt = (delayAt + 1) % latency;
            }
            out[2 * f] = out[2 * f + 1] = static_cast<float>(gain) * y;
        }
        if (buffer == interruptAtBuffer) {
            n60_rack_level_tap_interrupt(tap);
            continue;
        }
        n60_rack_level_tap_input(tap, in.data(), frames);
        n60_rack_level_tap_output(tap, out.data(), frames);
    }
    Result result = {0, -1, -1};
    result.status = n60_rack_level_tap_read(tap, &result.input, &result.output);
    n60_rack_level_tap_destroy(tap);
    return result;
}

static double decibels(const Result &r) { return 10.0 * std::log10(r.output / r.input); }

int main() {
    for (double rate : kRates) {
        const auto tone = [rate](uint64_t i) {
            return static_cast<float>(0.1 * std::sin(2.0 * kPi * 997.0 * static_cast<double>(i) / rate));
        };
        // Level steps every 700 ms, so a misaligned output would read a different difference.
        const auto programme = [rate, tone](uint64_t i) {
            return (static_cast<uint64_t>(static_cast<double>(i) / (0.7 * rate)) % 2 == 0 ? 1.0f : 0.25f) * tone(i);
        };
        for (double db : {6.0, -9.0, 0.0}) {
            const Result r = measure(rate, std::pow(10.0, db / 20.0), 0, programme);
            CHECK(r.status == N60_RACK_LEVEL_READY, "ready at %.0f: %d", rate, r.status);
            CHECK(std::fabs(decibels(r) - db) < 0.01, "gain at %.0f: %g for %g", rate, decibels(r), db);
        }
        const uint32_t latency = static_cast<uint32_t>(0.25 * rate);
        const Result late = measure(rate, 2.0, latency, programme);
        CHECK(late.status == N60_RACK_LEVEL_READY && std::fabs(decibels(late) - 6.0206) < 0.01,
              "latency at %.0f: %d %g", rate, late.status, decibels(late));

        const Result silent = measure(rate, 2.0, 0, [](uint64_t) { return 0.0f; });
        CHECK(silent.status == N60_RACK_LEVEL_TOO_QUIET && silent.input == 0 && silent.output == 0,
              "silence at %.0f: %d", rate, silent.status);
        // Half a second of programme in four seconds of silence is too little to judge.
        const Result brief = measure(rate, 2.0, 0, [rate, tone](uint64_t i) {
            return static_cast<double>(i) < 0.5 * rate ? tone(i) : 0.0f;
        });
        CHECK(brief.status == N60_RACK_LEVEL_TOO_QUIET, "brief at %.0f: %d", rate, brief.status);
        const Result unfinished = measure(rate, 2.0, 0, tone, 2.0);
        CHECK(unfinished.status == N60_RACK_LEVEL_MEASURING, "unfinished at %.0f: %d", rate, unfinished.status);
        const Result bad = measure(rate, 2.0, 0, [tone](uint64_t i) {
            return i == 1000 ? std::numeric_limits<float>::quiet_NaN() : tone(i);
        });
        CHECK(bad.status == N60_RACK_LEVEL_NOT_FINITE, "NaN at %.0f: %d", rate, bad.status);
        CHECK(measure(rate, 0.0, 0, tone).status == N60_RACK_LEVEL_IMPLAUSIBLE, "muted output at %.0f", rate);
        CHECK(measure(rate, std::pow(10.0, 30.0 / 20.0), 0, tone).status == N60_RACK_LEVEL_IMPLAUSIBLE,
              "30 dB at %.0f", rate);
        CHECK(measure(rate, 2.0, 0, tone, 4.5, 3).status == N60_RACK_LEVEL_INTERRUPTED, "interrupted at %.0f", rate);

        // Re-arming measures again from nothing.
        n60_rack_level_tap *tap = n60_rack_level_tap_create(rate, 1, nullptr, 0);
        std::vector<float> block(static_cast<size_t>(4.2 * rate)), louder(block.size());
        for (size_t i = 0; i < block.size(); ++i) {
            block[i] = tone(i);
            louder[i] = 2.0f * block[i];
        }
        for (const float *out : {louder.data(), block.data()}) {
            n60_rack_level_tap_arm(tap);
            n60_rack_level_tap_input(tap, block.data(), static_cast<uint32_t>(block.size()));
            n60_rack_level_tap_output(tap, out, static_cast<uint32_t>(block.size()));
            Result r = {0, 0, 0};
            r.status = n60_rack_level_tap_read(tap, &r.input, &r.output);
            CHECK(r.status == N60_RACK_LEVEL_READY && std::fabs(decibels(r) - (out == block.data() ? 0.0 : 6.0206)) < 0.01,
                  "re-arm at %.0f: %d %g", rate, r.status, decibels(r));
        }
        n60_rack_level_tap_destroy(tap);

        // Armed between the input and the output of a buffer: that output is not counted, so the next full
        // measurement reads the stage's gain alone.
        tap = n60_rack_level_tap_create(rate, 1, nullptr, 0);
        std::vector<float> loud(511);
        for (size_t i = 0; i < loud.size(); ++i) loud[i] = 8.0f * block[i];
        n60_rack_level_tap_input(tap, block.data(), 511);
        n60_rack_level_tap_arm(tap);
        n60_rack_level_tap_output(tap, loud.data(), 511);
        CHECK(n60_rack_level_tap_read(tap, nullptr, nullptr) == N60_RACK_LEVEL_MEASURING, "armed mid-buffer at %.0f", rate);
        n60_rack_level_tap_input(tap, block.data(), static_cast<uint32_t>(block.size()));
        n60_rack_level_tap_output(tap, louder.data(), static_cast<uint32_t>(louder.size()));
        Result mid = {0, 0, 0};
        mid.status = n60_rack_level_tap_read(tap, &mid.input, &mid.output);
        CHECK(mid.status == N60_RACK_LEVEL_READY && std::fabs(decibels(mid) - 6.0206) < 0.01,
              "after an arm mid-buffer at %.0f: %d %g", rate, mid.status, decibels(mid));
        n60_rack_level_tap_destroy(tap);
    }

    // A channel with weight 0 (LFE) is left out of both sides.
    const double weights[2] = {1.0, 0.0};
    n60_rack_level_tap *tap = n60_rack_level_tap_create(48000, 2, weights, 0);
    std::vector<float> in(2 * 201600), out(2 * 201600);
    for (size_t f = 0; f < 201600; ++f) {
        const float x = static_cast<float>(0.1 * std::sin(2.0 * kPi * 997.0 * static_cast<double>(f) / 48000));
        in[2 * f] = out[2 * f] = in[2 * f + 1] = x;
        out[2 * f + 1] = 5.0f * x;
    }
    n60_rack_level_tap_arm(tap);
    n60_rack_level_tap_input(tap, in.data(), 201600);
    n60_rack_level_tap_output(tap, out.data(), 201600);
    Result weighted = {0, 0, 0};
    weighted.status = n60_rack_level_tap_read(tap, &weighted.input, &weighted.output);
    CHECK(weighted.status == N60_RACK_LEVEL_READY && std::fabs(decibels(weighted)) < 1e-6, "weights: %d %g",
          weighted.status, decibels(weighted));
    n60_rack_level_tap_destroy(tap);

    CHECK(n60_rack_level_tap_create(0, 2, nullptr, 0) == nullptr, "zero rate");
    CHECK(n60_rack_level_tap_create(48000, 0, nullptr, 0) == nullptr, "no channels");
    CHECK(n60_rack_level_tap_create(48000, 33, nullptr, 0) == nullptr, "too many channels");
    const double negative[1] = {-1.0};
    CHECK(n60_rack_level_tap_create(48000, 1, negative, 0) == nullptr, "negative weight");

    // The trim: bit-exact at unity, ramps by at most one step per frame, lands on the target, never above unity.
    std::vector<float> buffer(2 * 4096, 0.3f);
    float gain = 1.0f;
    n60_trim_apply(buffer.data(), 4096, 2, &gain, 1.0f);
    CHECK(std::all_of(buffer.begin(), buffer.end(), [](float v) { return v == 0.3f; }), "unity is bit-exact");
    n60_trim_apply(buffer.data(), 4096, 2, &gain, 0.5f);
    CHECK(gain == 0.5f && buffer.back() == 0.15f, "lands on the target: %g %g", gain, buffer.back());
    float previous = 0.3f;
    for (size_t f = 0; f < 4096; ++f) {
        CHECK(buffer[2 * f] == buffer[2 * f + 1], "channels share the gain");
        CHECK(buffer[2 * f] <= previous && previous - buffer[2 * f] <= 0.3f * N60_TRIM_STEP * 1.01f, "step at %zu", f);
        previous = buffer[2 * f];
    }

    // A settled trim below unity is a plain gain over the whole buffer.
    std::fill(buffer.begin(), buffer.end(), 0.3f);
    n60_trim_apply(buffer.data(), 4096, 2, &gain, 0.5f);
    CHECK(gain == 0.5f && std::all_of(buffer.begin(), buffer.end(), [](float v) { return v == 0.15f; }), "settled");

    if (failures != 0) return 1;
    std::printf("rack level: ok\n");
    return 0;
}
