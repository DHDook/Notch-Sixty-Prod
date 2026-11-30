// Output start gate (E21 S12 part 4, G34). See core/include/n60/output_gate.h for the realtime contract.
#include "n60/output_gate.h"

#include <atomic>
#include <cstdlib>
#include <new>

struct N60OutputGate {
    std::atomic<uint32_t> minimumBufferedFrames;
    std::atomic<bool> open;
    std::atomic<uint64_t> fadeSequence;
    std::atomic<uint32_t> fadeFramesTotal;
};

extern "C" {

N60OutputGate* N60OutputGateCreate(void) {
    void* raw = std::calloc(1u, sizeof(N60OutputGate));
    if (raw == nullptr) return nullptr;
    N60OutputGate* gate = new (raw) N60OutputGate();
    N60OutputGateReset(gate);
    return gate;
}

void N60OutputGateDestroy(N60OutputGate* gate) {
    if (gate == nullptr) return;
    gate->~N60OutputGate();
    std::free(gate);
}

void N60OutputGateReset(N60OutputGate* gate) {
    gate->minimumBufferedFrames.store(0u, std::memory_order_relaxed);
    gate->open.store(true, std::memory_order_release);
    gate->fadeSequence.store(0u, std::memory_order_relaxed);
    gate->fadeFramesTotal.store(0u, std::memory_order_relaxed);
}

void N60OutputGateConfigure(N60OutputGate* gate, uint32_t minimumBufferedFrames, uint32_t fadeInFrames) {
    gate->minimumBufferedFrames.store(minimumBufferedFrames, std::memory_order_relaxed);
    gate->fadeSequence.fetch_add(1u, std::memory_order_acq_rel);
    gate->fadeFramesTotal.store(fadeInFrames, std::memory_order_relaxed);
    gate->fadeSequence.fetch_add(1u, std::memory_order_release);
    gate->open.store(minimumBufferedFrames == 0u, std::memory_order_release);
}

bool N60OutputGateIsOpen(const N60OutputGate* gate) N60_HOST_EFFECTS {
    return gate->open.load(std::memory_order_acquire);
}

uint32_t N60OutputGateFadeInFrames(const N60OutputGate* gate) {
    return gate->fadeFramesTotal.load(std::memory_order_relaxed);
}

bool N60OutputGateEvaluate(N60OutputGate* gate, uint64_t availableFrames, uint32_t blockFrames, bool adaptive) N60_HOST_EFFECTS {
    if (gate->open.load(std::memory_order_acquire)) return true;
    const uint32_t minimum = gate->minimumBufferedFrames.load(std::memory_order_relaxed);
    const bool ready = adaptive ? availableFrames >= minimum
                                : (availableFrames >= minimum && availableFrames >= blockFrames);
    if (!ready) return false;
    gate->open.store(true, std::memory_order_release);
    return true;
}

void N60OutputGateRearm(N60OutputGate* gate, n60_host_fade* fade) N60_HOST_EFFECTS {
    gate->open.store(false, std::memory_order_release);
    const uint32_t frames = gate->fadeFramesTotal.load(std::memory_order_relaxed);
    fade->totalFrames = frames;
    fade->remainingFrames = frames;
}

void N60OutputGateLatchFade(const N60OutputGate* gate, n60_host_fade* fade) N60_HOST_EFFECTS {
    const uint64_t before = gate->fadeSequence.load(std::memory_order_acquire);
    if ((before & 1u) != 0u || before == fade->appliedCommandSequence) return;
    const uint32_t total = gate->fadeFramesTotal.load(std::memory_order_relaxed);
    std::atomic_thread_fence(std::memory_order_acquire);
    const uint64_t after = gate->fadeSequence.load(std::memory_order_acquire);
    if (before != after || (after & 1u) != 0u) return;
    fade->appliedCommandSequence = after;
    fade->totalFrames = total;
    fade->remainingFrames = total;
}

}  // extern "C"
