// E21 G25: the ANC classes size their buffers in an init() that returns failure, so an allocation failure makes Create
// return null instead of aborting (the core builds with -fno-exceptions). This test fails the Nth nothrow allocation for
// every N until each Create succeeds: every earlier N must return null and leak nothing, and the first success must work.
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <new>

#include "n60/anc_guard.h"
#include "n60/ff_live.h"
#include "n60/fxlms.h"
#include "n60/remote_tonal.h"

static std::atomic<long> failAt{-1};      // the allocation index to fail; -1 = never
static std::atomic<long> counter{0};
static std::atomic<long> outstanding{0};

static void *injected(std::size_t n) noexcept {
    const long index = counter.fetch_add(1);
    if (failAt.load() >= 0 && index == failAt.load()) return nullptr;
    void *p = std::malloc(n ? n : 1);
    if (p != nullptr) outstanding.fetch_add(1);
    return p;
}
static void release(void *p) noexcept {
    if (p == nullptr) return;
    outstanding.fetch_sub(1);
    std::free(p);
}
// Only the nothrow forms are injected: every ANC Create uses them. The throwing forms stay on malloc.
void *operator new(std::size_t n) {
    void *p = std::malloc(n ? n : 1);
    if (p == nullptr) std::abort();
    outstanding.fetch_add(1);
    return p;
}
void *operator new[](std::size_t n) { return operator new(n); }
void *operator new(std::size_t n, const std::nothrow_t &) noexcept { return injected(n); }
void *operator new[](std::size_t n, const std::nothrow_t &) noexcept { return injected(n); }
void operator delete(void *p) noexcept { release(p); }
void operator delete[](void *p) noexcept { release(p); }
void operator delete(void *p, std::size_t) noexcept { release(p); }
void operator delete[](void *p, std::size_t) noexcept { release(p); }
void operator delete(void *p, const std::nothrow_t &) noexcept { release(p); }
void operator delete[](void *p, const std::nothrow_t &) noexcept { release(p); }

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::printf("FAIL %s:%d ", __FILE__, __LINE__); std::printf(__VA_ARGS__); std::printf("\n"); ++failures; } } while (0)

// Runs create() with the Nth allocation failing, for N = 0, 1, ... until it succeeds. Returns the number of failed tries.
template <class Create, class Destroy>
static long sweep(const char *name, double rate, Create create, Destroy destroy) {
    const long baseline = outstanding.load();
    long failedTries = 0;
    for (long n = 0; n < 100000; ++n) {
        counter = 0;
        failAt = n;
        auto *object = create();
        failAt = -1;
        if (object == nullptr) {
            ++failedTries;
            CHECK(outstanding.load() == baseline, "%s at %.0f Hz: a failed init at allocation %ld leaked %ld blocks", name,
                  rate, n, outstanding.load() - baseline);
            continue;
        }
        destroy(object);
        CHECK(outstanding.load() == baseline, "%s at %.0f Hz: destroy leaked", name, rate);
        break;
    }
    CHECK(failedTries > 0, "%s at %.0f Hz: no allocation failure was ever reached", name, rate);
    // The unfailed path still builds.
    auto *object = create();
    CHECK(object != nullptr, "%s at %.0f Hz: Create fails with no injected failure", name, rate);
    if (object != nullptr) destroy(object);
    return failedTries;
}

int main() {
    const double rates[] = {44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0};
    for (double rate : rates) {
        sweep("decimator", rate, [&] { return N60AncDecimatorCreate(rate); }, N60AncDecimatorDestroy);

        const N60AdaptiveTonalConfig tonal = N60AdaptiveTonalConfigDefault(rate);
        CHECK(N60AdaptiveTonalConfigIsValid(&tonal), "tonal default invalid at %.0f", rate);
        sweep("adaptive tonal", rate, [&] { return N60AdaptiveTonalCreate(&tonal); }, N60AdaptiveTonalDestroy);

        const N60BlockFxlmsConfig block = N60BlockFxlmsConfigDefault(rate);
        sweep("block fxlms", rate, [&] { return N60BlockFxlmsCreate(&block); }, N60BlockFxlmsDestroy);

        N60FeedForwardShadowConfig shadow = N60FeedForwardShadowConfigDefault(rate);
        sweep("shadow", rate, [&] { return N60FeedForwardShadowCreate(&shadow); }, N60FeedForwardShadowDestroy);
        shadow.driveSampleRate = rate;   // the echo stage buffers
        CHECK(N60FeedForwardShadowConfigIsValid(&shadow), "shadow with drive invalid at %.0f", rate);
        sweep("shadow with echo", rate, [&] { return N60FeedForwardShadowCreate(&shadow); }, N60FeedForwardShadowDestroy);

        N60FeedForwardSurveyConfig survey = N60FeedForwardSurveyConfigDefault(rate);
        survey.bandCount = 2;
        survey.bandHz[0] = 40.0;
        survey.bandHz[1] = 63.0;
        CHECK(N60FeedForwardSurveyConfigIsValid(&survey), "survey config invalid at %.0f", rate);
        sweep("survey", rate, [&] { return N60FeedForwardSurveyCreate(&survey); }, N60FeedForwardSurveyDestroy);

        N60FeedForwardLiveConfig live{};
        live.sampleRate = rate;
        live.maxBlockFrames = 1024;
        live.peakLimit = 0.5;
        CHECK(N60FeedForwardLiveConfigIsValid(&live), "live config invalid at %.0f", rate);
        sweep("feed-forward live", rate, [&] { return N60FeedForwardLiveCreate(&live); }, N60FeedForwardLiveDestroy);

        const N60RemoteTonalConfig remote = N60RemoteTonalConfigDefault(rate, 1.0e9);
        if (N60RemoteTonalConfigIsValid(&remote))
            sweep("remote tonal", rate, [&] { return N60RemoteTonalCreate(&remote); }, N60RemoteTonalDestroy);
    }
    std::printf(failures == 0 ? "anc init failure: ok\n" : "anc init failure: %d failures\n", failures);
    return failures == 0 ? 0 : 1;
}
