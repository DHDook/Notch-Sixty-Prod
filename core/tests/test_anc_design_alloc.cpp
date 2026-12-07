// E21 S14 (G31): allocation-failure harness for the ANC design maths (n60/anc_design.h). Replaces the global nothrow
// operator new with a countdown that fails the k-th allocation, then sweeps k over every allocation each entry point makes.
// Each call must either succeed or report the failure (N60_ANC_DESIGN_ERR_ALLOC or a null handle), never crash, and the
// upstream lead estimator must fail closed: after a failed ingest every later ingest reports the failure, estimate returns
// 0 and the two decimated streams stay the same length. Nothing here arms or enables a live ANC path.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <new>
#include <vector>

#include "n60/anc_design.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

// Fault injection: when armed, the nothrow allocation numbered `failAt` (0-based) returns null; `seen` counts them.
static bool armed = false;
static long failAt = -1;
static long seen = 0;
static bool injected = false;

static void *countedAlloc(std::size_t size) noexcept {
    if (armed) {
        if (seen++ == failAt) {
            injected = true;
            return nullptr;
        }
    }
    return std::malloc(size == 0 ? 1 : size);
}

void *operator new(std::size_t size, const std::nothrow_t &) noexcept { return countedAlloc(size); }
void *operator new[](std::size_t size, const std::nothrow_t &) noexcept { return countedAlloc(size); }
void operator delete(void *p, const std::nothrow_t &) noexcept { std::free(p); }
void operator delete[](void *p, const std::nothrow_t &) noexcept { std::free(p); }
// The plain forms share malloc/free so memory from either family can be released by the other's delete.
void *operator new(std::size_t size) {
    void *p = std::malloc(size == 0 ? 1 : size);
    if (p == nullptr) std::abort();
    return p;
}
void *operator new[](std::size_t size) {
    void *p = std::malloc(size == 0 ? 1 : size);
    if (p == nullptr) std::abort();
    return p;
}
void operator delete(void *p) noexcept { std::free(p); }
void operator delete[](void *p) noexcept { std::free(p); }
void operator delete(void *p, std::size_t) noexcept { std::free(p); }
void operator delete[](void *p, std::size_t) noexcept { std::free(p); }

static void arm(long k) {
    armed = true;
    failAt = k;
    seen = 0;
    injected = false;
}
static void disarm() { armed = false; }

static n60_anc_complex z(double re, double im = 0) { return n60_anc_complex{re, im}; }

static n60_anc_seat_band band(double f) {
    n60_anc_seat_band b{};
    b.frequencyHz = f;
    b.sourceToReference = z(1);
    b.sourceToListener = z(0.02);
    b.leftSecondaryAtListener = z(1);
    b.rightSecondaryAtListener = z(1);
    b.leftLeakageAtReference = z(0.2);
    b.rightLeakageAtReference = z(0.2);
    b.measuredCoherence = 0.98;
    return b;
}

static n60_anc_seat_options seatOptions() {
    n60_anc_seat_options o{};
    o.structSize = sizeof o;
    o.reserveSeconds = 0.006;
    o.minimumFrequencyHz = 25;
    o.maximumFrequencyHz = 150;
    o.maximumPerSourceTonePeakDBFS = -24;
    o.maximumAggregateSourcePeakDBFS = -18;
    o.bassConditioning = 0;
    o.pathChangeToleranceDB = 6;
    return o;
}

static const long kMaxSweep = 4096;
static const double kTwoPi = 6.283185307179586;

static void testLeadCreate() {
    long k = 0;
    for (; k < kMaxSweep; ++k) {
        arm(k);
        n60_anc_upstream_lead_estimator *e = n60_anc_upstream_lead_create(48000);
        disarm();
        if (injected) {
            CHECK(e == nullptr, "create must return null when allocation %ld fails", k);
            n60_anc_upstream_lead_destroy(e);
            continue;
        }
        CHECK(e != nullptr, "create without a failure");
        n60_anc_upstream_lead_destroy(e);
        break;
    }
    CHECK(k > 0 && k < kMaxSweep, "create sweep ended at %ld", k);
}

static void testSeatDesign() {
    n60_anc_seat_band b[3] = {band(40), band(65), band(100)};
    const n60_anc_seat_options o = seatOptions();
    long k = 0;
    int reported = 0;
    for (; k < kMaxSweep; ++k) {
        n60_anc_seat_band_result res[3];
        arm(k);
        const int32_t e = n60_anc_virtual_seat_design(b, 3, &o, res, nullptr, nullptr);
        disarm();
        if (!injected) {
            CHECK(e == 0, "design without a failure: %d", e);
            break;
        }
        // libstdc++'s std::stable_sort takes its scratch buffer through nothrow new and falls back to an in-place
        // sort when it fails, so an injected failure there is absorbed and the design still succeeds.
        CHECK(e == N60_ANC_DESIGN_ERR_ALLOC || e == 0, "design with allocation %ld failing returned %d", k, e);
        if (e == N60_ANC_DESIGN_ERR_ALLOC) ++reported;
    }
    CHECK(k < kMaxSweep, "design sweep did not end");
    CHECK(reported > 0, "no injected failure was reported by the design");
}

static void testFirCompile() {
    n60_anc_seat_band b[3] = {band(40), band(65), band(100)};
    const n60_anc_seat_options o = seatOptions();
    n60_anc_seat_band_result res[3];
    CHECK(n60_anc_virtual_seat_design(b, 3, &o, res, nullptr, nullptr) == 0, "design for fir");
    for (double rate : {48000.0, 384000.0}) {
        long k = 0;
        int reported = 0;
        for (; k < kMaxSweep; ++k) {
            n60_anc_fir_options fo{};
            fo.structSize = sizeof fo;
            fo.reserveSeconds = 0.006;
            fo.sampleRate = rate;
            fo.tapCount = 32;
            fo.pathChangeToleranceDB = 6;
            n60_anc_fir_result fr{};
            arm(k);
            const int32_t e = n60_anc_causal_fir_compile(b, res, 3, &fo, &fr);
            disarm();
            if (!injected) {
                CHECK(e == 0, "fir compile at %g without a failure: %d", rate, e);
                break;
            }
            // An injected failure in std::stable_sort's scratch buffer is absorbed (see testSeatDesign).
            CHECK(e == N60_ANC_DESIGN_ERR_ALLOC || e == 0, "fir compile at %g with allocation %ld failing returned %d", rate,
                  k, e);
            if (e == N60_ANC_DESIGN_ERR_ALLOC) ++reported;
        }
        CHECK(k < kMaxSweep, "fir sweep at %g did not end", rate);
        CHECK(reported > 0, "no injected failure was reported by the fir compile at %g", rate);
    }
}

// Stream growth: fail the k-th growth of either stream during a long ingest, then check the handle fails closed.
static void testIngestGrowth() {
    const double rate = 48000;
    const uint32_t frames = 48000 * 3;  // enough decimated samples to grow both streams past 8192 floats
    std::vector<float> ref(frames), err(frames);
    for (uint32_t i = 0; i < frames; ++i) {
        const double t = i / rate;
        ref[i] = static_cast<float>(0.5 * std::sin(kTwoPi * 60 * t) + 0.25 * std::sin(kTwoPi * 113 * t));
        err[i] = i >= 48 ? 0.8f * ref[i - 48] : 0.0f;
    }
    // Growth happens at 8192, 16384, ... decimated samples per stream (decimation 12 at 48 kHz: 144000 / 12 = 12000, so
    // one growth each from empty plus one doubling). Sweep every allocation the ingest makes.
    int growthFailures = 0;
    long k = 0;
    for (; k < 64; ++k) {
        n60_anc_upstream_lead_estimator *e = n60_anc_upstream_lead_create(rate);
        CHECK(e != nullptr, "create");
        if (e == nullptr) return;
        int32_t result = 0;
        arm(k);
        for (uint32_t i = 0; i < frames && result == 0; i += 4096) {
            const uint32_t n = frames - i < 4096 ? frames - i : 4096;
            result = n60_anc_upstream_lead_ingest(e, ref.data() + i, err.data() + i, n);
        }
        disarm();
        const uint32_t count = n60_anc_upstream_lead_decimated_count(e);
        std::vector<float> dr(count + 1), de(count + 1);
        CHECK(n60_anc_upstream_lead_decimated(e, dr.data(), de.data(), count) == count, "copy out after k=%ld", k);
        n60_anc_upstream_estimate est{};
        if (!injected) {
            CHECK(result == 0, "ingest without a failure: %d", result);
            CHECK(n60_anc_upstream_lead_estimate(e, &est) == 1, "estimate without a failure");
            n60_anc_upstream_lead_destroy(e);
            break;
        }
        ++growthFailures;
        CHECK(result == N60_ANC_DESIGN_ERR_ALLOC, "ingest with allocation %ld failing returned %d", k, result);
        // Fails closed: later ingests keep reporting the failure without touching the streams, and no estimate.
        CHECK(n60_anc_upstream_lead_ingest(e, ref.data(), err.data(), 4096) == N60_ANC_DESIGN_ERR_ALLOC,
              "ingest after failure must keep failing");
        CHECK(n60_anc_upstream_lead_decimated_count(e) == count, "count changed after a failed handle ingested");
        CHECK(n60_anc_upstream_lead_estimate(e, &est) == 0, "estimate after failure must be 0");
        n60_anc_upstream_lead_mark_discontinuity(e);
        CHECK(n60_anc_upstream_lead_ingest(e, ref.data(), err.data(), 4096) == N60_ANC_DESIGN_ERR_ALLOC,
              "a discontinuity does not clear the failure");
        n60_anc_upstream_lead_destroy(e);
    }
    CHECK(growthFailures >= 2, "expected at least two growth allocations, saw %d", growthFailures);
    CHECK(k < 64, "ingest sweep did not end");
}

int main() {
    testLeadCreate();
    testSeatDesign();
    testFirCompile();
    testIngestGrowth();
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("anc_design_alloc: ok\n");
    return 0;
}
