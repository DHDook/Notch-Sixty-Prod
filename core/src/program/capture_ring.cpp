// Bounded SPSC capture ring (E21 S12 part 4, G34). See core/include/n60/capture_ring.h for the realtime contract.
#include "n60/capture_ring.h"

#include <atomic>
#include <cstdlib>
#include <cstring>
#include <new>

struct N60CaptureRing {
    uint32_t capacityFrames;
    uint32_t elementBytes;
    uint32_t planes;
    uint32_t anchorCapacity;
    uint8_t* data;
    N60CaptureRingAnchor* anchors;
    std::atomic<uint32_t> demand;
    std::atomic<uint64_t> writeIndex;
    std::atomic<uint64_t> readIndex;
    std::atomic<uint64_t> capturedFrames;
    std::atomic<uint64_t> droppedFrames;
    std::atomic<uint64_t> anchorWriteIndex;
    std::atomic<uint64_t> anchorReadIndex;
    std::atomic<uint64_t> droppedAnchors;
};

static bool isPowerOfTwo(uint32_t v) { return v != 0u && (v & (v - 1u)) == 0u; }

extern "C" {

N60CaptureRing* N60CaptureRingCreate(
    uint32_t capacityFrames, uint32_t elementBytes, uint32_t planes, uint32_t anchorCapacity) {
    if (!isPowerOfTwo(capacityFrames) || elementBytes == 0u || planes < 1u || planes > 2u
        || (anchorCapacity != 0u && !isPowerOfTwo(anchorCapacity))) {
        return nullptr;
    }
    void* raw = std::calloc(1u, sizeof(N60CaptureRing));
    if (raw == nullptr) return nullptr;
    N60CaptureRing* ring = new (raw) N60CaptureRing();
    ring->capacityFrames = capacityFrames;
    ring->elementBytes = elementBytes;
    ring->planes = planes;
    ring->anchorCapacity = anchorCapacity;
    ring->data = static_cast<uint8_t*>(std::calloc(static_cast<size_t>(capacityFrames) * planes, elementBytes));
    if (anchorCapacity != 0u) {
        ring->anchors = static_cast<N60CaptureRingAnchor*>(std::calloc(anchorCapacity, sizeof(N60CaptureRingAnchor)));
    }
    if (ring->data == nullptr || (anchorCapacity != 0u && ring->anchors == nullptr)) {
        N60CaptureRingDestroy(ring);
        return nullptr;
    }
    return ring;
}

void N60CaptureRingDestroy(N60CaptureRing* ring) {
    if (ring == nullptr) return;
    std::free(ring->data);
    std::free(ring->anchors);
    ring->~N60CaptureRing();
    std::free(ring);
}

void N60CaptureRingReset(N60CaptureRing* ring) {
    ring->demand.store(0u, std::memory_order_release);
    ring->writeIndex.store(0u, std::memory_order_release);
    ring->readIndex.store(0u, std::memory_order_release);
    ring->capturedFrames.store(0u, std::memory_order_relaxed);
    ring->droppedFrames.store(0u, std::memory_order_relaxed);
    ring->anchorWriteIndex.store(0u, std::memory_order_release);
    ring->anchorReadIndex.store(0u, std::memory_order_release);
    ring->droppedAnchors.store(0u, std::memory_order_relaxed);
}

void N60CaptureRingSetDemand(N60CaptureRing* ring, uint32_t demand) N60_HOST_EFFECTS {
    ring->demand.store(demand, std::memory_order_release);
}

uint32_t N60CaptureRingExchangeDemand(N60CaptureRing* ring, uint32_t demand) N60_HOST_EFFECTS {
    return ring->demand.exchange(demand, std::memory_order_acq_rel);
}

uint32_t N60CaptureRingDemand(const N60CaptureRing* ring) N60_HOST_EFFECTS {
    return ring->demand.load(std::memory_order_acquire);
}

void N60CaptureRingDiscard(N60CaptureRing* ring) N60_HOST_EFFECTS {
    const uint64_t write = ring->writeIndex.load(std::memory_order_acquire);
    ring->readIndex.store(write, std::memory_order_release);
}

void N60CaptureRingGetSnapshot(const N60CaptureRing* ring, N60CaptureRingSnapshot* out) N60_HOST_EFFECTS {
    std::memset(out, 0, sizeof(*out));
    out->demand = ring->demand.load(std::memory_order_acquire);
    const uint64_t rd = ring->readIndex.load(std::memory_order_acquire);
    const uint64_t wr = ring->writeIndex.load(std::memory_order_acquire);
    uint64_t avail = wr >= rd ? wr - rd : 0u;
    if (avail > ring->capacityFrames) avail = ring->capacityFrames;
    out->availableFrames = static_cast<uint32_t>(avail);
    if (ring->anchorCapacity != 0u) {
        const uint64_t ard = ring->anchorReadIndex.load(std::memory_order_acquire);
        const uint64_t awr = ring->anchorWriteIndex.load(std::memory_order_acquire);
        uint64_t aavail = awr >= ard ? awr - ard : 0u;
        if (aavail > ring->anchorCapacity) aavail = ring->anchorCapacity;
        out->availableAnchors = static_cast<uint32_t>(aavail);
    }
    out->capturedFrames = ring->capturedFrames.load(std::memory_order_relaxed);
    out->droppedFrames = ring->droppedFrames.load(std::memory_order_relaxed);
    out->droppedAnchors = ring->droppedAnchors.load(std::memory_order_relaxed);
}

void N60CaptureRingBeginWrite(N60CaptureRing* ring, uint32_t frames, N60CaptureRingWriter* w) N60_HOST_EFFECTS {
    std::memset(w, 0, sizeof(*w));
    const uint64_t cap = ring->capacityFrames;
    w->writeIndex = ring->writeIndex.load(std::memory_order_relaxed);
    const uint64_t rd = ring->readIndex.load(std::memory_order_acquire);
    w->planes[0] = ring->data;
    w->planes[1] = ring->planes > 1u ? ring->data + static_cast<size_t>(cap) * ring->elementBytes : nullptr;
    w->mask = ring->capacityFrames - 1u;
    w->elementBytes = ring->elementBytes;
    w->index = static_cast<uint32_t>(w->writeIndex) & w->mask;
    // `used` saturates to a full ring when the read index is ahead (never expected), as the bridge always did.
    const uint64_t used = w->writeIndex >= rd ? w->writeIndex - rd : cap;
    if (ring->anchorCapacity != 0u) {
        w->anchorWriteIndex = ring->anchorWriteIndex.load(std::memory_order_relaxed);
        const uint64_t ard = ring->anchorReadIndex.load(std::memory_order_acquire);
        const uint64_t anchorUsed = w->anchorWriteIndex >= ard ? w->anchorWriteIndex - ard : ring->anchorCapacity;
        if (used + frames <= cap && anchorUsed < ring->anchorCapacity) w->framesToWrite = frames;
    } else {
        const uint64_t freeFrames = used < cap ? cap - used : 0u;
        w->framesToWrite = frames < freeFrames ? frames : static_cast<uint32_t>(freeFrames);
    }
}

void N60CaptureRingCommit(
    N60CaptureRing* ring, const N60CaptureRingWriter* w, uint32_t requestedFrames, uint64_t outputHostTime,
    uint32_t anchorReserved) N60_HOST_EFFECTS {
    if (ring->anchorCapacity != 0u) {
        if (w->framesToWrite > 0u) {
            // The anchor is published before the frames so a reader that sees frames can always find its anchor.
            ring->anchors[w->anchorWriteIndex & (ring->anchorCapacity - 1u)] =
                N60CaptureRingAnchor{outputHostTime, w->writeIndex, w->framesToWrite, anchorReserved};
            ring->anchorWriteIndex.store(w->anchorWriteIndex + 1u, std::memory_order_release);
            ring->writeIndex.store(w->writeIndex + w->framesToWrite, std::memory_order_release);
            ring->capturedFrames.fetch_add(w->framesToWrite, std::memory_order_relaxed);
        } else if (requestedFrames > 0u) {
            ring->droppedFrames.fetch_add(requestedFrames, std::memory_order_relaxed);
            ring->droppedAnchors.fetch_add(1u, std::memory_order_relaxed);
        }
        return;
    }
    ring->writeIndex.store(w->writeIndex + w->framesToWrite, std::memory_order_release);
    ring->capturedFrames.fetch_add(w->framesToWrite, std::memory_order_relaxed);
    if (w->framesToWrite < requestedFrames) {
        ring->droppedFrames.fetch_add(requestedFrames - w->framesToWrite, std::memory_order_relaxed);
    }
}

uint32_t N60CaptureRingRead(N60CaptureRing* ring, void* destination, void* destination2, uint32_t capacityFrames) N60_HOST_EFFECTS {
    if (capacityFrames == 0u) return 0u;
    const uint64_t rd = ring->readIndex.load(std::memory_order_relaxed);
    const uint64_t wr = ring->writeIndex.load(std::memory_order_acquire);
    const uint64_t avail = wr >= rd ? wr - rd : 0u;
    const uint32_t n = capacityFrames < avail ? capacityFrames : static_cast<uint32_t>(avail);
    if (n == 0u) return 0u;
    const uint32_t cap = ring->capacityFrames;
    const uint32_t at = static_cast<uint32_t>(rd) & (cap - 1u);
    uint32_t first = n;
    if (first > cap - at) first = cap - at;
    const size_t eb = ring->elementBytes;
    const uint8_t* plane0 = ring->data;
    std::memcpy(destination, plane0 + static_cast<size_t>(at) * eb, first * eb);
    if (first < n) std::memcpy(static_cast<uint8_t*>(destination) + first * eb, plane0, (n - first) * eb);
    if (destination2 != nullptr && ring->planes > 1u) {
        const uint8_t* plane1 = ring->data + static_cast<size_t>(cap) * eb;
        std::memcpy(destination2, plane1 + static_cast<size_t>(at) * eb, first * eb);
        if (first < n) std::memcpy(static_cast<uint8_t*>(destination2) + first * eb, plane1, (n - first) * eb);
    }
    ring->readIndex.store(rd + n, std::memory_order_release);
    return n;
}

uint32_t N60CaptureRingReadAnchors(N60CaptureRing* ring, N60CaptureRingAnchor* destination, uint32_t capacityAnchors) N60_HOST_EFFECTS {
    if (ring->anchorCapacity == 0u || capacityAnchors == 0u) return 0u;
    const uint64_t rd = ring->anchorReadIndex.load(std::memory_order_relaxed);
    const uint64_t wr = ring->anchorWriteIndex.load(std::memory_order_acquire);
    const uint64_t avail = wr >= rd ? wr - rd : 0u;
    const uint32_t n = capacityAnchors < avail ? capacityAnchors : static_cast<uint32_t>(avail);
    for (uint32_t i = 0; i < n; ++i) destination[i] = ring->anchors[(rd + i) & (ring->anchorCapacity - 1u)];
    ring->anchorReadIndex.store(rd + n, std::memory_order_release);
    return n;
}

}  // extern "C"
