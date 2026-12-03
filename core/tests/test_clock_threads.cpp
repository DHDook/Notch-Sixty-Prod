// E37 S2 (G2): the resampler ring and the satellite object with a real master thread and a real satellite thread.
// Meant for ThreadSanitizer (macos-full core-tsan) and also run plainly by ctest. The master pushes as fast as the ring
// accepts, the satellite pulls with `recentre` and `relock` interleaved at random-ish intervals, and the control thread
// polls the status. Passing means no data race report, no crash, and every counter consistent at the end.
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <thread>
#include <vector>

#include "n60/clock.h"

static int failures = 0;
#define CHECK(cond, ...)                                                                                              \
    do {                                                                                                              \
        if (!(cond)) {                                                                                                \
            ++failures;                                                                                               \
            std::printf("FAIL %s:%d: ", __FILE__, __LINE__);                                                          \
            std::printf(__VA_ARGS__);                                                                                 \
            std::printf("\n");                                                                                        \
        }                                                                                                             \
    } while (0)

namespace {
const bool kLite = std::getenv("N60_TSAN_LITE") != nullptr;

void ringThreads(uint32_t halvings) {
    n60_clock_resampler_config cfg;
    n60_clock_resampler_config_default(&cfg, 48000, 48000, 2);
    cfg.lowFrequencyHalvings = halvings;
    n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
    CHECK(r != nullptr, "create");
    if (!r) return;
    std::atomic<bool> stop{false};
    std::atomic<uint64_t> pushed{0};
    const int pulls = kLite ? 3000 : 20000;
    std::thread master([&] {
        std::vector<float> in(2 * 256, 0.25f);
        while (!stop.load(std::memory_order_relaxed)) {
            pushed.fetch_add(n60_clock_resampler_push(r, in.data(), 256), std::memory_order_relaxed);
            std::this_thread::yield();
        }
    });
    std::thread poller([&] {
        n60_clock_resampler_status st;
        while (!stop.load(std::memory_order_relaxed)) {
            n60_clock_resampler_status_get(r, &st);
            std::this_thread::yield();
        }
    });
    std::vector<float> out(2 * 192);
    n60_clock_control ctl{};
    uint64_t seed = 12345;
    for (int i = 0; i < pulls; ++i) {
        seed = seed * 6364136223846793005ull + 1442695040888963407ull;
        ctl.ratioPpm = static_cast<double>(static_cast<int64_t>(seed >> 40) % 400) - 200.0;
        ctl.mute = (i % 97) == 0;
        n60_clock_resampler_pull(r, out.data(), 192, &ctl);
        if ((seed >> 33) % 16 == 0) n60_clock_resampler_recentre(r);  // interleaved with the producer's pushes
    }
    stop.store(true);
    master.join();
    poller.join();
    n60_clock_resampler_status st;
    n60_clock_resampler_status_get(r, &st);
    CHECK(st.pushedFrames == pushed.load(), "halvings %u: pushed %llu counted %llu", halvings, static_cast<unsigned long long>(pushed.load()),
          static_cast<unsigned long long>(st.pushedFrames));
    n60_clock_resampler_destroy(r);
}

void satelliteThreads(uint32_t flags) {
    n60_satellite_config c{};
    c.structSize = sizeof c;
    c.channels = 2;
    c.masterRate = 48000;
    c.satelliteRate = 48000;
    c.masterBufferFrames = 256;
    c.satelliteBufferFrames = 192;
    c.flags = flags;  // 0 or N60_CLOCK_FOLLOW_PROGRAM (E37 S2b)
    n60_satellite *s = n60_satellite_create(&c);
    CHECK(s != nullptr, "create satellite");
    if (!s) return;
    std::atomic<bool> stop{false};
    std::thread master([&] {
        std::vector<float> in(2 * 256, 0.25f);
        double t = 1.0;
        while (!stop.load(std::memory_order_relaxed)) {
            n60_satellite_push(s, in.data(), 256, t);
            t += 256.0 / 48000.0 * 0.5;  // virtual time runs fast; the loop sees a clock 2x too fast and loses lock: fine
            std::this_thread::yield();
        }
    });
    std::thread control([&] {
        n60_satellite_status st;
        uint32_t k = 0;
        while (!stop.load(std::memory_order_relaxed)) {
            n60_satellite_status_get(s, &st);
            if ((++k % 64) == 0) n60_satellite_relock(s);
            if ((k % 100) == 0) n60_satellite_set_muted(s, (k / 100) & 1u);
            std::this_thread::yield();
        }
    });
    std::vector<float> out(2 * 192);
    double t = 1.0;
    const int pulls = kLite ? 3000 : 20000;
    for (int i = 0; i < pulls; ++i) {
        n60_satellite_render(s, out.data(), 192, t);
        t += 192.0 / 48000.0;
    }
    stop.store(true);
    master.join();
    control.join();
    n60_satellite_destroy(s);
}
}  // namespace

int main() {
    ringThreads(0);
    ringThreads(2);
    satelliteThreads(0);
    satelliteThreads(N60_CLOCK_FOLLOW_PROGRAM);  // program mode: relock and mute interleaved with push and render
    if (failures == 0) std::printf("clock threads ok\n");
    return failures == 0 ? 0 : 1;
}
