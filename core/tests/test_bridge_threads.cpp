// E21 S12 part 5 (G62, G63): the stereo bridge's ports under real concurrency and at production sizes.
//  - Capture ring, single producer and single consumer on two threads, at the bridge's three production capacities
//    (65536 analysis, 131072 ambient, 262144 two-plane anchored drive with 4096 anchors) and callback sizes of 10 ms at
//    each standard rate up to 384 kHz (3840 frames). The consumer sees every recorded frame once, in order, with both planes
//    in step, and anchors that tile the recorded frames exactly. Run under ThreadSanitizer in macos-full (core-tsan).
//  - Output gate: the callback thread evaluates, re-arms and latches while the control thread reconfigures; every latched
//    fade is a whole configured value (the even/odd sequence never exposes a half-written pair) and sequences only grow.
//  - Tile write equals frame-by-frame write on interleaved, split and wide buffer layouts (G62).
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

#include "n60/capture_ring.h"
#include "n60/output_gate.h"
#include "n60/speaker_output_map.h"

namespace {
std::atomic<int> failures{0};
void check(bool ok, const char* what) {
    if (!ok) { std::fprintf(stderr, "FAIL %s\n", what); failures.fetch_add(1); }
}

struct Pair { float a, b; };

// Producer offers `blocks` callbacks of `block` frames; each recorded frame carries its index since Reset. The consumer
// drains concurrently in its own chunk size until the producer is done and the ring is empty.
void runSpsc(uint32_t capacity, uint32_t planes, uint32_t anchorCapacity, uint32_t block, uint32_t blocks, const char* name) {
    N60CaptureRing* ring = N60CaptureRingCreate(capacity, sizeof(Pair), planes, anchorCapacity);
    check(ring != nullptr, name);
    if (ring == nullptr) return;
    N60CaptureRingSetDemand(ring, 1u);
    std::atomic<bool> done{false};
    std::atomic<uint64_t> recorded{0};

    std::thread producer([&] {
        uint64_t written = 0;
        for (uint32_t cb = 0; cb < blocks; ++cb) {
            N60CaptureRingWriter w;
            N60CaptureRingBeginWrite(ring, block, &w);
            for (uint32_t i = 0; i < w.framesToWrite; ++i) {
                const float v = static_cast<float>(written + i);
                *static_cast<Pair*>(N60CaptureRingWriterSlot(&w, 0u)) = Pair{v, 1.0f};
                if (planes == 2u) *static_cast<Pair*>(N60CaptureRingWriterSlot(&w, 1u)) = Pair{-v, 2.0f};
                N60CaptureRingWriterAdvance(&w);
            }
            N60CaptureRingCommit(ring, &w, block, 5000u + cb, 0u);
            written += w.framesToWrite;
            if (w.framesToWrite < block) std::this_thread::yield();  // ring full: the consumer catches up
        }
        recorded.store(written, std::memory_order_release);
        done.store(true, std::memory_order_release);
    });

    uint64_t next = 0, anchorFrames = 0, nextAnchorIndex = 0;
    bool ordered = true, planesInStep = true, anchorsTile = true;
    std::vector<Pair> a(1000u), b(1000u);
    std::vector<N60CaptureRingAnchor> anchors(64u);
    for (;;) {
        const bool finished = done.load(std::memory_order_acquire);
        if (planes == 2u) {
            const uint32_t n = N60CaptureRingReadAnchors(ring, anchors.data(), 64u);
            for (uint32_t i = 0; i < n; ++i) {
                if (anchors[i].firstFrameIndex != nextAnchorIndex) anchorsTile = false;
                nextAnchorIndex = anchors[i].firstFrameIndex + anchors[i].frames;
                anchorFrames += anchors[i].frames;
            }
        }
        const uint32_t n = N60CaptureRingRead(ring, a.data(), planes == 2u ? b.data() : nullptr, 1000u);
        for (uint32_t i = 0; i < n; ++i, ++next) {
            if (a[i].a != static_cast<float>(next)) ordered = false;
            if (planes == 2u && b[i].a != -static_cast<float>(next)) planesInStep = false;
        }
        if (n == 0u) {
            if (finished) {
                // The producer is done; one more pass picks up anything committed between the flag and the last read.
                if (N60CaptureRingRead(ring, a.data(), planes == 2u ? b.data() : nullptr, 1000u) == 0u) break;
            } else {
                std::this_thread::yield();
            }
        }
    }
    producer.join();
    // Anchors published with the frames: drain the rest now that the producer is stopped.
    if (planes == 2u) {
        for (;;) {
            const uint32_t n = N60CaptureRingReadAnchors(ring, anchors.data(), 64u);
            if (n == 0u) break;
            for (uint32_t i = 0; i < n; ++i) {
                if (anchors[i].firstFrameIndex != nextAnchorIndex) anchorsTile = false;
                nextAnchorIndex = anchors[i].firstFrameIndex + anchors[i].frames;
                anchorFrames += anchors[i].frames;
            }
        }
    }
    N60CaptureRingSnapshot snap;
    N60CaptureRingGetSnapshot(ring, &snap);
    check(ordered, name);
    check(planesInStep, name);
    check(anchorsTile, name);
    check(snap.capturedFrames == recorded.load(), name);
    check(next == recorded.load(), name);  // every recorded frame was read exactly once
    if (std::getenv("N60_BRIDGE_THREADS_VERBOSE")) std::printf("%s block %u: recorded %llu of %llu\n", name, block, (unsigned long long)recorded.load(), (unsigned long long)block * blocks);
    check(snap.capturedFrames + snap.droppedFrames == static_cast<uint64_t>(block) * blocks, name);
    if (planes == 2u) {
        // Anchors can be dropped when the reader lags (counted); the ones read are contiguous in the recorded frames.
        check(anchorFrames <= recorded.load(), name);
    }
    N60CaptureRingDestroy(ring);
}

void testRingThreads(uint32_t blocks) {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        const uint32_t block = static_cast<uint32_t>(rate * 0.010);  // 10 ms; 3840 frames at 384 kHz
        runSpsc(65536u, 1u, 0u, block, blocks, "analysis ring 65536");
        runSpsc(131072u, 1u, 0u, block, blocks, "ambient ring 131072");
        runSpsc(262144u, 2u, 4096u, block, blocks, "speaker drive ring 262144 anchored");
    }
}

// The anchored ring never splits a callback: at 384 kHz block sizes a full ring drops whole callbacks and the anchors
// still tile exactly the frames that were kept.
void testAnchoredFullAt384k() {
    const uint32_t cap = 262144u, block = 3840u;
    N60CaptureRing* ring = N60CaptureRingCreate(cap, sizeof(Pair), 2u, 4096u);
    check(ring != nullptr, "anchored production create");
    if (ring == nullptr) return;
    uint64_t recorded = 0;
    uint32_t droppedBlocks = 0;
    for (uint32_t cb = 0; cb < 80u; ++cb) {  // 80 * 3840 = 307200 > 262144: the tail does not fit
        N60CaptureRingWriter w;
        N60CaptureRingBeginWrite(ring, block, &w);
        if (w.framesToWrite == 0u) ++droppedBlocks;
        else check(w.framesToWrite == block, "callback recorded whole or not at all");
        for (uint32_t i = 0; i < w.framesToWrite; ++i) {
            *static_cast<Pair*>(N60CaptureRingWriterSlot(&w, 0u)) = Pair{static_cast<float>(recorded + i), 0.0f};
            *static_cast<Pair*>(N60CaptureRingWriterSlot(&w, 1u)) = Pair{0.0f, 0.0f};
            N60CaptureRingWriterAdvance(&w);
        }
        N60CaptureRingCommit(ring, &w, block, 9000u + cb, 0u);
        recorded += w.framesToWrite;
    }
    check(recorded == 68u * block && droppedBlocks == 12u, "68 whole callbacks fit in 262144 frames");
    N60CaptureRingSnapshot snap;
    N60CaptureRingGetSnapshot(ring, &snap);
    check(snap.availableFrames == recorded && snap.availableAnchors == 68u && snap.droppedAnchors == 12u, "anchored counters at 384 kHz");
    std::vector<N60CaptureRingAnchor> anchors(128u);
    check(N60CaptureRingReadAnchors(ring, anchors.data(), 128u) == 68u, "read all anchors");
    bool tile = true;
    for (uint32_t i = 0; i < 68u; ++i) tile = tile && anchors[i].firstFrameIndex == static_cast<uint64_t>(i) * block && anchors[i].frames == block && anchors[i].outputHostTime == 9000u + i;
    check(tile, "anchors tile the recorded frames");
    N60CaptureRingDestroy(ring);
}

void testGateThreads(uint32_t rounds) {
    N60OutputGate* gate = N60OutputGateCreate();
    check(gate != nullptr, "gate create");
    if (gate == nullptr) return;
    std::atomic<bool> stop{false};
    std::thread control([&] {
        for (uint32_t i = 0; i < rounds; ++i) N60OutputGateConfigure(gate, 100u + (i % 7u), 480u * (1u + (i % 9u)));
        stop.store(true, std::memory_order_release);
    });
    n60_host_fade fade = {};
    uint64_t lastSequence = 0;
    bool whole = true, monotonic = true;
    uint32_t spins = 0;
    while (!stop.load(std::memory_order_acquire) || spins < 4u) {
        if (stop.load(std::memory_order_acquire)) ++spins;
        N60OutputGateLatchFade(gate, &fade);
        if (fade.appliedCommandSequence != lastSequence) {
            if (fade.appliedCommandSequence < lastSequence || (fade.appliedCommandSequence & 1u) != 0u) monotonic = false;
            lastSequence = fade.appliedCommandSequence;
            if (fade.totalFrames == 0u || fade.totalFrames % 480u != 0u || fade.totalFrames > 480u * 9u || fade.remainingFrames != fade.totalFrames) whole = false;
        }
        (void)N60OutputGateEvaluate(gate, 5000u, 256u, true);
        if (N60OutputGateIsOpen(gate)) N60OutputGateRearm(gate, &fade);
    }
    control.join();
    check(whole, "latched fade is always a whole configured value");
    check(monotonic, "applied sequence is even and only grows");
    N60OutputGateDestroy(gate);
}

// G62: the tile write is the frame write repeated, on every buffer layout the same-device path meets.
void testTileEqualsFrames() {
    const N60SpeakerOutputRouteDescriptor routes[4] = {
        {N60SpeakerOutputBusLeftFullRange, 0u}, {N60SpeakerOutputBusRightFullRange, 3u},
        {N60SpeakerOutputBusSubMono, 5u}, {N60SpeakerOutputBusLeftLow, 7u}};
    N60SameDeviceOutputMap map;
    check(N60SameDeviceOutputMapCompile(8u, routes, 4u, &map), "map compile");
    const uint32_t frames = 128u, first = 256u, total = 1024u;
    std::vector<N60SpeakerBusFrame> busFrames(frames);
    for (uint32_t f = 0; f < frames; ++f)
        for (uint32_t b = 0; b < N60SpeakerOutputBusCount; ++b) busFrames[f].values[b] = static_cast<float>(f * 16u + b) * 0.001f;
    const uint32_t layouts[3][3] = {{8u, 0u, 0u}, {2u, 6u, 0u}, {3u, 2u, 3u}};  // channels per buffer, 0 = unused
    for (const auto& layout : layouts) {
        std::vector<std::vector<float>> viaFrames, viaTile;
        std::vector<N60OutputBuffer> bufsA, bufsB;
        uint32_t count = 0;
        for (uint32_t ch : layout) if (ch != 0u) ++count;
        viaFrames.assign(count, {}); viaTile.assign(count, {});
        for (uint32_t i = 0; i < count; ++i) {
            viaFrames[i].assign(static_cast<size_t>(total) * layout[i], 9.0f);  // stale non-zero data must be cleared
            viaTile[i] = viaFrames[i];
            bufsA.push_back({layout[i], static_cast<uint32_t>(viaFrames[i].size() * sizeof(float)), viaFrames[i].data()});
            bufsB.push_back({layout[i], static_cast<uint32_t>(viaTile[i].size() * sizeof(float)), viaTile[i].data()});
        }
        bool ok = true;
        for (uint32_t f = 0; f < frames; ++f) ok = ok && N60SameDeviceOutputMapWriteFrame(&map, &busFrames[f], bufsA.data(), count, first + f);
        check(ok, "frame writes");
        check(N60SameDeviceOutputMapWriteFrames(&map, busFrames.data(), frames, bufsB.data(), count, first), "tile write");
        for (uint32_t i = 0; i < count; ++i) check(viaFrames[i] == viaTile[i], "tile write equals frame writes");
        // All or nothing: a tile that runs past the buffer end writes nothing.
        std::vector<std::vector<float>> before = viaTile;
        check(!N60SameDeviceOutputMapWriteFrames(&map, busFrames.data(), frames, bufsB.data(), count, total - frames + 1u), "tile past the end refused");
        for (uint32_t i = 0; i < count; ++i) check(before[i] == viaTile[i], "refused tile writes nothing");
    }
    check(!N60SameDeviceOutputMapWriteFrames(&map, busFrames.data(), frames, nullptr, 0u, 0u), "no buffers refused");
    check(N60SameDeviceOutputMapWriteFrames(&map, busFrames.data(), 0u, nullptr, 0u, 0u) == false, "no buffers refused for an empty tile too");
}
}  // namespace

int main() {
    // N60_TSAN_LITE shortens the run: ThreadSanitizer slows the loops about tenfold.
    const bool lite = std::getenv("N60_TSAN_LITE") != nullptr;
    testRingThreads(lite ? 60u : 400u);
    testAnchoredFullAt384k();
    testGateThreads(lite ? 20000u : 200000u);
    testTileEqualsFrames();
    if (failures.load() == 0) std::puts("bridge threads: ok");
    return failures.load() == 0 ? 0 : 1;
}
