// E23 S6 (G11): n60_graph_prepare / n60_graph_publish_prepared, the two halves of n60_graph_publish, at the eight standard
// rates. Checks, against a twin graph that publishes the same description with n60_graph_publish:
//   1. A topology change with a long FIR, prepared on another thread while the graph renders, renders bit-identically to
//      the twin through warm-up, fade and after; the rebuild status (completed count) and latency match.
//   2. The rebuild policy is read at publish_prepared, not at prepare: a linear fade set after prepare is the one used.
//   3. A second prepared snapshot queued before the realtime thread runs supersedes the first, as with n60_graph_publish.
//   4. Errors: an ABI mismatch or a bad stage fails prepare with NULL out; a prepared snapshot of another rate is refused
//      with BAD_ARGUMENT and stays owned by the caller, which can free it; free(NULL) is a no-op.
//   5. Several prepares run at once on different threads (no shared state).
//   6. E23 S6b (G96): n60_graph_validate returns what prepare returns for a valid or refused description, allocating
//      nothing, so a host can refuse an edit on the caller before it builds on another thread.
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <thread>
#include <vector>

#include "n60/graph.h"

// Under ThreadSanitizer the runtime already defines operator new/delete (replacing them is a link error with the static
// Linux runtime), so the allocation counter is compiled out there and the "allocates nothing" checks pass vacuously: the
// plain harness (ctest) covers them, and the thread-safety checks all still run (E1, nightly core-tsan).
#if defined(__SANITIZE_THREAD__)
#define N60_TEST_TSAN 1
#elif defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define N60_TEST_TSAN 1
#endif
#endif

// Counts allocations while `counting` is set (validate must allocate nothing).
static std::atomic<bool> counting{false};
static std::atomic<long> allocations{0};
#ifndef N60_TEST_TSAN
void *operator new(std::size_t n) { if (counting.load()) allocations.fetch_add(1); return std::malloc(n ? n : 1); }
void *operator new[](std::size_t n) { if (counting.load()) allocations.fetch_add(1); return std::malloc(n ? n : 1); }
void operator delete(void *p) noexcept { std::free(p); }
void operator delete[](void *p) noexcept { std::free(p); }
void operator delete(void *p, std::size_t) noexcept { std::free(p); }
void operator delete[](void *p, std::size_t) noexcept { std::free(p); }
#endif

namespace {
int failures = 0;
void check(bool ok, const char *what, double rate) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.0f\n", what, rate); ++failures; }
}
constexpr double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
constexpr uint32_t kBlock = 256;
constexpr uint32_t kLanes = 2;

uint64_t mix(uint64_t x) {
    x += 0x9E3779B97F4A7C15ull;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ull;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBull;
    return x ^ (x >> 31);
}
float noise(uint64_t pos, uint64_t seed) {
    return static_cast<float>(static_cast<int64_t>(mix(pos * 64 + seed * 0x1000193ull)) >> 40) / 8388608.0f * 0.25f;
}
std::vector<float> decaying(uint32_t taps, uint64_t seed) {
    std::vector<float> h(taps);
    for (uint32_t n = 0; n < taps; ++n) h[n] = noise(n, seed) * 0.05f * static_cast<float>(std::exp(-6.0 * n / taps));
    h[0] = 0.5f;
    return h;
}

struct Built {
    std::deque<std::vector<float>> store;
    std::vector<n60_stage_desc> stages;
    n60_graph_desc desc{};
    void begin(double rate) {
        std::memset(&desc, 0, sizeof desc);
        desc.structSize = sizeof desc;
        desc.abiVersion = N60_GRAPH_ABI_VERSION;
        desc.sampleRate = rate;
        desc.maxBlockFrames = kBlock;
        desc.inputChannels = desc.outputChannels = kLanes;
        desc.firScheme = N60_FIR_SCHEME_NONUNIFORM;
    }
    void add(uint32_t kind, uint32_t id, std::vector<float> p) {
        n60_stage_desc s;
        std::memset(&s, 0, sizeof s);
        s.structSize = sizeof s;
        s.kind = kind;
        s.stageId = id;
        s.laneA = N60_LANE_ALL;
        s.paramCount = static_cast<uint32_t>(p.size());
        store.push_back(std::move(p));
        s.params = s.paramCount == 0 ? nullptr : store.back().data();
        stages.push_back(s);
    }
    const n60_graph_desc *finish() {
        desc.stages = stages.data();
        desc.stageCount = static_cast<uint32_t>(stages.size());
        return &desc;
    }
};

// Variant 0: gain and PEQ. Variant 1: adds a long FIR (the expensive part of a publish). Variant 2: another FIR.
const n60_graph_desc *chain(Built &b, double rate, int variant) {
    b.begin(rate);
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_GAIN, 3, {0.8f});
    b.add(N60_STAGE_PEQ, 5, {0, 120, 4, 1.0f, 0, 3000, -3, 0.7f});
    if (variant >= 1) b.add(N60_STAGE_FIR, 9, decaying(variant == 1 ? 16384 : 8192, static_cast<uint64_t>(variant)));
    b.add(N60_STAGE_FINAL_METER, 30, {});
    return b.finish();
}

struct Rig {
    n60_graph *g = nullptr;
    std::vector<float> in[kLanes], out[kLanes];
    explicit Rig(const n60_graph_desc *d) {
        if (n60_graph_build(d, &g) != N60_STATUS_OK) g = nullptr;
        for (uint32_t c = 0; c < kLanes; ++c) { in[c].assign(kBlock, 0); out[c].assign(kBlock, 0); }
    }
    ~Rig() { if (g) n60_graph_retire(g); }
    void block(uint64_t index) {
        const float *ip[kLanes];
        float *op[kLanes];
        for (uint32_t c = 0; c < kLanes; ++c) {
            for (uint32_t n = 0; n < kBlock; ++n) in[c][n] = noise(index * kBlock + n, c + 1);
            ip[c] = in[c].data();
            op[c] = out[c].data();
        }
        n60_graph_process(g, ip, op, kBlock);
    }
    n60_rebuild_status status() const {
        n60_rebuild_status s;
        std::memset(&s, 0, sizeof s);
        s.structSize = sizeof s;
        n60_graph_get_rebuild_status(g, &s);
        return s;
    }
};

bool sameOut(const Rig &a, const Rig &b) {
    for (uint32_t c = 0; c < kLanes; ++c)
        if (std::memcmp(a.out[c].data(), b.out[c].data(), kBlock * sizeof(float)) != 0) return false;
    return true;
}

// Renders both rigs until both rebuilds are done (and some blocks after); true when every block matched bit for bit.
bool renderTogether(Rig &a, Rig &b, uint64_t &index, uint64_t extra) {
    bool same = true;
    uint64_t after = 0, guard = 0;
    while (after < extra && guard < 20000) {
        a.block(index);
        b.block(index);
        ++index;
        ++guard;
        same = same && sameOut(a, b);
        n60_graph_collect(a.g);
        n60_graph_collect(b.g);
        if (a.status().state == 0 && b.status().state == 0) ++after;
    }
    return same && guard < 20000;
}

void setLinear(n60_graph *g, bool linear) {
    n60_rebuild_options o;
    std::memset(&o, 0, sizeof o);
    o.structSize = sizeof o;
    o.fadeMs = 20;
    o.reserved = linear ? 1u : 0u;
    n60_graph_set_rebuild_options(g, &o);
}

void runRate(double rate) {
    Built b0, b0t, b1, b2;
    Rig twin(chain(b0, rate, 0)), rig(chain(b0t, rate, 0));
    check(twin.g != nullptr && rig.g != nullptr, "build", rate);
    if (twin.g == nullptr || rig.g == nullptr) return;
    uint64_t index = 0;
    for (int i = 0; i < 8; ++i) { twin.block(index); rig.block(index); ++index; }

    // 1. Prepared on another thread while the graph renders; queued on this (control) thread.
    const n60_graph_desc *d1 = chain(b1, rate, 1);
    n60_graph_prepared *p = nullptr;
    n60_status prepSt = N60_STATUS_BAD_ARGUMENT;
    std::thread worker([&] { prepSt = n60_graph_prepare(d1, &p); });
    for (int i = 0; i < 4; ++i) { twin.block(index); rig.block(index); ++index; }
    worker.join();
    check(prepSt == N60_STATUS_OK && p != nullptr, "prepare on a worker thread", rate);
    if (p == nullptr) return;
    const n60_rebuild_status before = rig.status();
    check(n60_graph_publish(twin.g, d1) == N60_STATUS_OK, "twin publish", rate);
    check(n60_graph_publish_prepared(rig.g, p) == N60_STATUS_OK, "publish_prepared", rate);
    check(renderTogether(twin, rig, index, 16), "prepared rebuild renders bit-identically to publish", rate);
    check(rig.status().completed == before.completed + 1 && twin.status().completed == rig.status().completed,
          "prepared rebuild completes once", rate);
    check(n60_graph_latency_frames(rig.g) == n60_graph_latency_frames(twin.g), "latency matches", rate);

    // 2. The fade law is read at publish_prepared: prepare first, then switch both graphs to the linear law.
    Built b0b;
    const n60_graph_desc *d0 = chain(b0b, rate, 0);
    p = nullptr;
    check(n60_graph_prepare(d0, &p) == N60_STATUS_OK, "prepare back", rate);
    setLinear(twin.g, true);
    setLinear(rig.g, true);
    check(n60_graph_publish(twin.g, d0) == N60_STATUS_OK, "twin publish back", rate);
    check(n60_graph_publish_prepared(rig.g, p) == N60_STATUS_OK, "publish_prepared back", rate);
    check(renderTogether(twin, rig, index, 4), "linear fade set after prepare is the one used", rate);
    setLinear(twin.g, false);
    setLinear(rig.g, false);

    // 3. Two prepared snapshots before the realtime thread runs: the second supersedes the first.
    Built b1b;
    n60_graph_prepared *pa = nullptr, *pb = nullptr;
    check(n60_graph_prepare(chain(b1b, rate, 1), &pa) == N60_STATUS_OK, "prepare a", rate);
    const n60_graph_desc *d2 = chain(b2, rate, 2);
    check(n60_graph_prepare(d2, &pb) == N60_STATUS_OK, "prepare b", rate);
    check(n60_graph_publish(twin.g, d2) == N60_STATUS_OK, "twin publish d2", rate);
    check(n60_graph_publish_prepared(rig.g, pa) == N60_STATUS_OK, "publish_prepared a", rate);
    check(n60_graph_publish_prepared(rig.g, pb) == N60_STATUS_OK, "publish_prepared b", rate);
    check(renderTogether(twin, rig, index, 4), "the later prepared snapshot supersedes the earlier", rate);
    check(twin.status().completed == rig.status().completed, "superseded publish completes as the twin", rate);

    // 4. Errors.
    Built bad;
    n60_graph_desc wrongAbi = *chain(bad, rate, 0);
    wrongAbi.abiVersion = N60_GRAPH_ABI_VERSION + 1;
    n60_graph_prepared *q = reinterpret_cast<n60_graph_prepared *>(&wrongAbi);
    check(n60_graph_prepare(&wrongAbi, &q) == N60_STATUS_ABI_MISMATCH && q == nullptr, "ABI mismatch fails prepare", rate);
    Built badStage;
    chain(badStage, rate, 0);
    badStage.add(N60_STAGE_GAIN, 3, {0.5f});  // duplicate stage id
    q = reinterpret_cast<n60_graph_prepared *>(&wrongAbi);
    check(n60_graph_prepare(badStage.finish(), &q) != N60_STATUS_OK && q == nullptr, "a bad stage fails prepare", rate);
    Built other;
    q = nullptr;
    check(n60_graph_prepare(chain(other, rate == 48000 ? 96000 : 48000, 0), &q) == N60_STATUS_OK, "prepare other rate", rate);
    check(n60_graph_publish_prepared(rig.g, q) == N60_STATUS_BAD_ARGUMENT, "another rate is refused", rate);
    check(rig.status().state == 0, "a refused prepared snapshot changes nothing", rate);
    n60_graph_prepared_free(q);  // still the caller's
    Built otherBlock;
    otherBlock.begin(rate);
    q = nullptr;
    const n60_graph_desc *ob = chain(otherBlock, rate, 0);
    n60_graph_desc ob2 = *ob;
    ob2.maxBlockFrames = kBlock * 2;
    check(n60_graph_prepare(&ob2, &q) == N60_STATUS_OK, "prepare other block size", rate);
    check(n60_graph_publish_prepared(rig.g, q) == N60_STATUS_BAD_ARGUMENT, "another block size is refused", rate);
    n60_graph_prepared_free(q);
    n60_graph_prepared_free(nullptr);
    check(n60_graph_publish_prepared(rig.g, nullptr) == N60_STATUS_BAD_ARGUMENT, "NULL prepared", rate);
    check(n60_graph_prepare(nullptr, &q) == N60_STATUS_BAD_ARGUMENT && q == nullptr, "NULL desc", rate);

    // 6. validate agrees with prepare and allocates nothing.
    Built v1, v2;
    const n60_graph_desc *longDesc = chain(v1, rate, 1);
    const n60_graph_desc *shortDesc = chain(v2, rate, 0);
    const n60_graph_desc *badDesc = badStage.finish();
    allocations.store(0);
    counting.store(true);
    const n60_status validLong = n60_graph_validate(longDesc);
    const n60_status validShort = n60_graph_validate(shortDesc);
    const n60_status refusedAbi = n60_graph_validate(&wrongAbi);
    const n60_status refusedStage = n60_graph_validate(badDesc);
    counting.store(false);
    check(allocations.load() == 0, "validate allocates nothing", rate);
    check(validLong == N60_STATUS_OK && validShort == N60_STATUS_OK, "validate accepts what prepare builds", rate);
    check(refusedAbi == N60_STATUS_ABI_MISMATCH, "validate refuses an ABI mismatch as prepare does", rate);
    q = nullptr;
    const n60_status preparedStage = n60_graph_prepare(badStage.finish(), &q);
    check(refusedStage != N60_STATUS_OK && refusedStage == preparedStage, "validate refuses a bad stage with prepare's status", rate);
    n60_graph_prepared_free(q);
    check(n60_graph_validate(nullptr) == N60_STATUS_BAD_ARGUMENT, "validate NULL desc", rate);
    Built wrongRate;
    n60_graph_desc slow = *chain(wrongRate, rate, 0);
    slow.sampleRate = 1000;
    q = nullptr;
    check(n60_graph_validate(&slow) == n60_graph_prepare(&slow, &q) && q == nullptr, "validate refuses an out-of-range rate", rate);
    // The arena limit (the check the S6b refactor moved into layoutArena): 80 maximum-length delays need more than 2 GiB.
    Built huge;
    huge.begin(rate);
    huge.add(N60_STAGE_SANITISE, 1, {});
    for (uint32_t k = 0; k < 80; ++k) {
        huge.add(N60_STAGE_DELAY, 100 + k, {0});
        huge.stages.back().capacityFrames = N60_GRAPH_MAX_DELAY_FRAMES;
    }
    huge.add(N60_STAGE_FINAL_METER, 30, {});
    const n60_graph_desc *hugeDesc = huge.finish();
    allocations.store(0);
    counting.store(true);
    const n60_status hugeValid = n60_graph_validate(hugeDesc);
    counting.store(false);
    check(allocations.load() == 0, "validate allocates nothing over the arena limit", rate);
    q = nullptr;
    const n60_status hugePrepared = n60_graph_prepare(hugeDesc, &q);
    check(hugeValid == N60_STATUS_OUT_OF_MEMORY && hugePrepared == N60_STATUS_OUT_OF_MEMORY && q == nullptr,
          "validate and prepare refuse a graph over the arena limit", rate);
    n60_graph_prepared_free(q);
}

void concurrentPrepares() {
    constexpr int kThreads = 4;
    std::vector<std::thread> threads;
    n60_status st[kThreads];
    n60_graph_prepared *out[kThreads] = {};
    Built b[kThreads];
    const n60_graph_desc *d[kThreads];
    for (int t = 0; t < kThreads; ++t) d[t] = chain(b[t], kRates[t * 2 + 1], 1 + (t & 1));
    for (int t = 0; t < kThreads; ++t) threads.emplace_back([&, t] { st[t] = n60_graph_prepare(d[t], &out[t]); });
    for (auto &th : threads) th.join();
    for (int t = 0; t < kThreads; ++t) {
        check(st[t] == N60_STATUS_OK && out[t] != nullptr, "concurrent prepare", kRates[t * 2 + 1]);
        n60_graph_prepared_free(out[t]);
    }
}
}  // namespace

int main() {
    for (double rate : kRates) runRate(rate);
    concurrentPrepares();
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("n60core prepare: all checks passed\n");
    return 0;
}
