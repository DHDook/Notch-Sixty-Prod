// E36 S8b: processing-off forward routing (n60/vd_forward.h). The builders are control plane; n60_vd_forward_mix_routed
// is realtime (no allocation, lock, exception or system call; a fixed stack table).
#include "n60/vd_forward.h"

#include <cstddef>
#include <cstring>

namespace {

void put(n60_vd_forward_route *routes, uint32_t capacity, uint32_t &count, uint32_t ring, uint32_t out, float weight) {
    if (count >= capacity) return;
    routes[count].ringChannel = ring;
    routes[count].outChannel = out;
    routes[count].weight = weight;
    routes[count].reserved = 0;
    ++count;
}

}  // namespace

extern "C" {

uint32_t n60_vd_forward_routes_speaker(const N60SameDeviceOutputMap *map, uint32_t outputChannels,
                                       n60_vd_forward_route *routes, uint32_t capacity) {
    if (routes == nullptr || capacity == 0) return 0;
    if (capacity > N60_VD_FORWARD_MAX_ROUTES) capacity = N60_VD_FORWARD_MAX_ROUTES;
    uint32_t count = 0;
    if (map == nullptr || !map->valid) {
        if (outputChannels == 0) return 0;
        if (outputChannels == 1) {
            put(routes, capacity, count, 0, 0, 0.5f);
            put(routes, capacity, count, 1, 0, 0.5f);
        } else {
            put(routes, capacity, count, 0, 0, 1.0f);
            put(routes, capacity, count, 1, 1, 1.0f);
        }
        return count;
    }
    const uint32_t routeCount = map->routeCount < N60_SPEAKER_OUTPUT_MAX_ROUTES ? map->routeCount : N60_SPEAKER_OUTPUT_MAX_ROUTES;
    for (uint32_t r = 0; r < routeCount; ++r) {
        const N60SpeakerOutputRouteDescriptor &route = map->routes[r];
        if (route.physicalChannelIndex >= map->physicalChannelCount) continue;
        if (route.bus == N60SpeakerOutputBusLeftFullRange) put(routes, capacity, count, 0, route.physicalChannelIndex, 1.0f);
        else if (route.bus == N60SpeakerOutputBusRightFullRange) put(routes, capacity, count, 1, route.physicalChannelIndex, 1.0f);
        // Low, Mid and High buses are ways of an active speaker and the sub bus is a subwoofer: never forwarded.
    }
    return count;
}

uint32_t n60_vd_forward_routes_nchannel(const N60ProgramChannelLayout *ringLayout, const N60ProgramChannelLayout *programLayout,
                                        const N60LiveNChannelOutputMap *map, n60_vd_forward_route *routes, uint32_t capacity) {
    if (ringLayout == nullptr || programLayout == nullptr || map == nullptr || routes == nullptr || !map->valid) return 0;
    if (capacity > N60_VD_FORWARD_MAX_ROUTES) capacity = N60_VD_FORWARD_MAX_ROUTES;
    const uint32_t ringCount = ringLayout->channelCount < N60_MAX_PROGRAM_CHANNELS ? ringLayout->channelCount : N60_MAX_PROGRAM_CHANNELS;
    const uint32_t programCount =
        programLayout->channelCount < N60_MAX_PROGRAM_CHANNELS ? programLayout->channelCount : N60_MAX_PROGRAM_CHANNELS;
    const uint32_t lanes = map->routedLaneCount < N60_LIVE_MAX_PHYSICAL_CHANNELS ? map->routedLaneCount : N60_LIVE_MAX_PHYSICAL_CHANNELS;
    uint32_t count = 0;
    for (uint32_t p = 0; p < programCount; ++p) {
        const N60ProgramChannelRole role = programLayout->channels[p];
        if (role == N60ProgramChannelRoleUnused) continue;
        uint32_t ring = UINT32_MAX;
        for (uint32_t r = 0; r < ringCount; ++r) {
            if (ringLayout->channels[r] == role) { ring = r; break; }
        }
        if (ring == UINT32_MAX) continue;
        uint32_t physical = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
        if (lanes == 0) {
            physical = map->physicalChannelForProgram[p];
        } else {
            uint32_t found = 0;
            for (uint32_t lane = 0; lane < lanes; ++lane) {
                if (map->routedLaneProgramChannel[lane] != p || map->routedLaneIsSub[lane] != 0u) continue;
                ++found;
                physical = map->physicalChannelForRoutedLane[lane];
            }
            // A role on several lanes is a speaker split into ways: unprocessed full range must not reach its drivers.
            if (found != 1u) physical = N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED;
        }
        if (physical == N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED || physical >= map->physicalChannelCount) continue;
        put(routes, capacity, count, ring, physical, 1.0f);
    }
    return count;
}

uint32_t n60_vd_forward_routes_window(n60_vd_forward_route *routes, uint32_t count,
                                      uint32_t firstChannel, uint32_t channelCount) {
    if (routes == nullptr) return 0;
    if (count > N60_VD_FORWARD_MAX_ROUTES) count = N60_VD_FORWARD_MAX_ROUTES;
    uint32_t kept = 0;
    for (uint32_t r = 0; r < count; ++r) {
        const uint32_t channel = routes[r].outChannel;
        if (channel < firstChannel || channel - firstChannel >= channelCount) continue;
        routes[kept] = routes[r];
        routes[kept].outChannel = channel - firstChannel;
        ++kept;
    }
    return kept;
}

uint32_t n60_vd_forward_mix_routed(n60_vd_forward *s, float target, float step, const float *in, uint32_t inCh,
                                   const n60_vd_forward_route *routes, uint32_t routeCount, const N60OutputBuffer *buffers,
                                   uint32_t bufferCount, uint32_t firstFrame, uint32_t frames) {
    if (s == nullptr) return 0;
    if (!(target > 0.0f)) target = 0.0f;  // also NaN
    if (target > 1.0f) target = 1.0f;
    if (!(step > 0.0f)) step = 1.0f;
    if (in == nullptr) inCh = 0;
    if (routes == nullptr) routeCount = 0;
    if (buffers == nullptr) bufferCount = 0;
    if (routeCount > N60_VD_FORWARD_MAX_ROUTES) routeCount = N60_VD_FORWARD_MAX_ROUTES;

    // Zero the block in every buffer, then resolve each route to a base pointer and a stride once.
    for (uint32_t b = 0; b < bufferCount; ++b) {
        const N60OutputBuffer &buffer = buffers[b];
        if (buffer.data == nullptr || buffer.channels == 0) continue;
        const size_t frameBytes = static_cast<size_t>(buffer.channels) * sizeof(float);
        const size_t start = static_cast<size_t>(firstFrame) * frameBytes;
        if (start >= buffer.byteSize) continue;
        size_t bytes = static_cast<size_t>(frames) * frameBytes;
        if (bytes > buffer.byteSize - start) bytes = buffer.byteSize - start;
        std::memset(static_cast<char *>(buffer.data) + start, 0, bytes);
    }
    struct Lane { float *base; uint32_t stride; uint32_t ring; float weight; };
    Lane lanes[N60_VD_FORWARD_MAX_ROUTES];
    uint32_t laneCount = 0;
    for (uint32_t r = 0; r < routeCount; ++r) {
        if (routes[r].ringChannel >= inCh) continue;
        uint32_t channel = routes[r].outChannel;
        for (uint32_t b = 0; b < bufferCount; ++b) {
            const N60OutputBuffer &buffer = buffers[b];
            if (channel >= buffer.channels) { channel -= buffer.channels; continue; }
            const size_t needed = (static_cast<size_t>(firstFrame) + frames) * buffer.channels * sizeof(float);
            if (buffer.data != nullptr && needed <= buffer.byteSize) {
                lanes[laneCount].base = static_cast<float *>(buffer.data) + static_cast<size_t>(firstFrame) * buffer.channels + channel;
                lanes[laneCount].stride = buffer.channels;
                lanes[laneCount].ring = routes[r].ringChannel;
                lanes[laneCount].weight = routes[r].weight;
                ++laneCount;
            }
            break;
        }
    }

    float g = s->gain;
    for (uint32_t i = 0; i < frames; ++i) {
        if (g < target) { g += step; if (g > target) g = target; }
        else if (g > target) { g -= step; if (g < target) g = target; }
        const float *frame = inCh != 0 ? in + static_cast<size_t>(i) * inCh : nullptr;
        for (uint32_t l = 0; l < laneCount; ++l) {
            lanes[l].base[static_cast<size_t>(i) * lanes[l].stride] += frame[lanes[l].ring] * lanes[l].weight * g;
        }
    }
    s->gain = g;
    return g > 0.0f ? 1u : 0u;
}

}  // extern "C"
