// Program transport ring (E21 S12 part 3): port of N60ProgramTransportCore.h. See
// core/include/n60/program_transport_core.h for the realtime contract.
#include "n60/program_transport_core.h"

#include <atomic>
#include <cstdlib>
#include <cstring>
#include <new>

struct N60ProgramTransport {
    uint32_t capacityFrames;
    N60ProgramChannelLayout canonicalLayout;
    N60ProgramTransportFrame* frames;
    std::atomic<uint64_t> writeIndex;
    std::atomic<uint64_t> readIndex;
    std::atomic<uint64_t> capturedFrames;
    std::atomic<uint64_t> consumedFrames;
    std::atomic<uint64_t> overrunFrames;
    std::atomic<uint64_t> underrunFrames;
    std::atomic<uint64_t> unsupportedBufferLayouts;
};

extern "C" {

N60ProgramTransport* N60ProgramTransportCreate(uint32_t capacityFrames, N60ProgramChannelLayout canonicalLayout) {
    if (capacityFrames == 0u || !N60ProgramChannelLayoutIsValid(&canonicalLayout)) return nullptr;
    void* raw = std::calloc(1u, sizeof(N60ProgramTransport));
    if (raw == nullptr) return nullptr;
    N60ProgramTransport* transport = new (raw) N60ProgramTransport();
    transport->frames = static_cast<N60ProgramTransportFrame*>(
        std::calloc(capacityFrames, sizeof(N60ProgramTransportFrame)));
    if (transport->frames == nullptr) {
        std::free(raw);
        return nullptr;
    }
    transport->capacityFrames = capacityFrames;
    transport->canonicalLayout = canonicalLayout;
    return transport;
}

void N60ProgramTransportDestroy(N60ProgramTransport* transport) {
    if (transport == nullptr) return;
    std::free(transport->frames);
    transport->frames = nullptr;
    std::free(transport);
}

void N60ProgramTransportReset(N60ProgramTransport* transport) {
    if (transport == nullptr) return;
    if (transport->frames != nullptr) {
        std::memset(transport->frames, 0, static_cast<size_t>(transport->capacityFrames) * sizeof(N60ProgramTransportFrame));
    }
    transport->writeIndex.store(0u, std::memory_order_relaxed);
    transport->readIndex.store(0u, std::memory_order_relaxed);
    transport->capturedFrames.store(0u, std::memory_order_relaxed);
    transport->consumedFrames.store(0u, std::memory_order_relaxed);
    transport->overrunFrames.store(0u, std::memory_order_relaxed);
    transport->underrunFrames.store(0u, std::memory_order_relaxed);
    transport->unsupportedBufferLayouts.store(0u, std::memory_order_relaxed);
}

bool N60ProgramTransportLayoutMatches(const N60ProgramTransport* transport, const N60ProgramChannelLayout* layout) {
    if (transport == nullptr || layout == nullptr || !N60ProgramChannelLayoutIsValid(layout)
        || transport->canonicalLayout.channelCount != layout->channelCount) {
        return false;
    }
    for (uint32_t channel = 0; channel < layout->channelCount; ++channel) {
        if (transport->canonicalLayout.channels[channel] != layout->channels[channel]) return false;
    }
    return true;
}

bool N60ProgramTransportEnqueueFrame(N60ProgramTransport* transport, const N60ProgramTransportFrame* frame) {
    if (transport == nullptr || frame == nullptr || transport->frames == nullptr) return false;
    const uint64_t writeIndex = transport->writeIndex.load(std::memory_order_relaxed);
    const uint64_t readIndex = transport->readIndex.load(std::memory_order_acquire);
    const uint64_t used = writeIndex >= readIndex ? writeIndex - readIndex : transport->capacityFrames;
    if (used >= transport->capacityFrames) {
        transport->overrunFrames.fetch_add(1u, std::memory_order_relaxed);
        return false;
    }
    transport->frames[static_cast<uint32_t>(writeIndex % transport->capacityFrames)] = *frame;
    transport->writeIndex.store(writeIndex + 1u, std::memory_order_release);
    transport->capturedFrames.fetch_add(1u, std::memory_order_relaxed);
    return true;
}

bool N60ProgramTransportDequeueFrame(N60ProgramTransport* transport, N60ProgramTransportFrame* frameOut) {
    if (transport == nullptr || frameOut == nullptr || transport->frames == nullptr) return false;
    const uint64_t readIndex = transport->readIndex.load(std::memory_order_relaxed);
    const uint64_t writeIndex = transport->writeIndex.load(std::memory_order_acquire);
    if (writeIndex <= readIndex) {
        transport->underrunFrames.fetch_add(1u, std::memory_order_relaxed);
        std::memset(frameOut, 0, sizeof(*frameOut));
        return false;
    }
    *frameOut = transport->frames[static_cast<uint32_t>(readIndex % transport->capacityFrames)];
    transport->readIndex.store(readIndex + 1u, std::memory_order_release);
    transport->consumedFrames.fetch_add(1u, std::memory_order_relaxed);
    return true;
}

uint32_t N60ProgramTransportCapacityFrames(const N60ProgramTransport* transport) {
    return transport == nullptr ? 0u : transport->capacityFrames;
}

uint32_t N60ProgramTransportEnqueueBatch(N60ProgramTransport* transport, uint32_t frameCount,
                                         N60ProgramTransportFrameSource source, void* context) {
    if (transport == nullptr || source == nullptr || transport->frames == nullptr) return 0u;
    const uint64_t writeIndex = transport->writeIndex.load(std::memory_order_relaxed);
    const uint64_t readIndex = transport->readIndex.load(std::memory_order_acquire);
    const uint64_t used = writeIndex >= readIndex ? writeIndex - readIndex : transport->capacityFrames;
    const uint64_t available = used < transport->capacityFrames ? transport->capacityFrames - used : 0u;
    const uint32_t requested = frameCount < available ? frameCount : static_cast<uint32_t>(available);
    uint32_t written = 0u;
    uint32_t ringIndex = static_cast<uint32_t>(writeIndex % transport->capacityFrames);
    for (; written < requested; ++written) {
        N60ProgramTransportFrame canonical;
        std::memset(&canonical, 0, sizeof(canonical));
        if (!source(context, written, &canonical)) {
            transport->unsupportedBufferLayouts.fetch_add(1u, std::memory_order_relaxed);
            break;
        }
        transport->frames[ringIndex] = canonical;
        ringIndex += 1u;
        if (ringIndex == transport->capacityFrames) ringIndex = 0u;
    }
    transport->writeIndex.store(writeIndex + written, std::memory_order_release);
    transport->capturedFrames.fetch_add(written, std::memory_order_relaxed);
    if (written < frameCount) transport->overrunFrames.fetch_add(frameCount - written, std::memory_order_relaxed);
    return written;
}

void N60ProgramTransportRecordUnsupportedBufferLayout(N60ProgramTransport* transport) {
    if (transport == nullptr) return;
    transport->unsupportedBufferLayouts.fetch_add(1u, std::memory_order_relaxed);
}

N60ProgramTransportSnapshot N60ProgramTransportGetSnapshot(const N60ProgramTransport* transport) {
    N60ProgramTransportSnapshot out;
    std::memset(&out, 0, sizeof(out));
    if (transport == nullptr) return out;
    const uint64_t writeIndex = transport->writeIndex.load(std::memory_order_acquire);
    const uint64_t readIndex = transport->readIndex.load(std::memory_order_acquire);
    const uint64_t buffered = writeIndex >= readIndex ? writeIndex - readIndex : 0u;
    out.capturedFrames = transport->capturedFrames.load(std::memory_order_relaxed);
    out.consumedFrames = transport->consumedFrames.load(std::memory_order_relaxed);
    out.overrunFrames = transport->overrunFrames.load(std::memory_order_relaxed);
    out.underrunFrames = transport->underrunFrames.load(std::memory_order_relaxed);
    out.unsupportedBufferLayouts = transport->unsupportedBufferLayouts.load(std::memory_order_relaxed);
    out.bufferedFrames = buffered > UINT32_MAX ? UINT32_MAX : static_cast<uint32_t>(buffered);
    return out;
}

}  // extern "C"
