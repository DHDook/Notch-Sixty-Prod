// Same-device speaker output map (E21 S12 part 4, G34): port of the Core-Audio-free half of N60RealtimeAudioBridge.c.
#include "n60/speaker_output_map.h"

#include <cmath>
#include <cstring>

namespace {
bool busIsValid(N60SpeakerOutputBus bus) {
    return bus >= N60SpeakerOutputBusLeftFullRange && bus < N60SpeakerOutputBusCount;
}
bool frameIsAddressable(const N60OutputBuffer& buffer, uint32_t frameIndex) {
    if (buffer.data == nullptr || buffer.channels == 0u) return false;
    const uint64_t bytesPerFrame = static_cast<uint64_t>(sizeof(float)) * buffer.channels;
    return (static_cast<uint64_t>(frameIndex) + 1u) * bytesPerFrame <= buffer.byteSize;
}
}  // namespace

extern "C" {

N60SpeakerBusFrame N60SpeakerBusFrameMakeSilence(void) N60_HOST_EFFECTS {
    N60SpeakerBusFrame frame = {};
    return frame;
}

bool N60SpeakerBusFrameSet(N60SpeakerBusFrame* frame, N60SpeakerOutputBus bus, float value) N60_HOST_EFFECTS {
    if (frame == nullptr || !busIsValid(bus) || !std::isfinite(value)) return false;
    frame->values[static_cast<uint32_t>(bus)] = value;
    return true;
}

float N60SpeakerBusFrameGet(const N60SpeakerBusFrame* frame, N60SpeakerOutputBus bus) N60_HOST_EFFECTS {
    if (frame == nullptr || !busIsValid(bus)) return 0.0f;
    return frame->values[static_cast<uint32_t>(bus)];
}

bool N60SameDeviceOutputMapCompile(
    uint32_t physicalChannelCount,
    const N60SpeakerOutputRouteDescriptor* routes,
    uint32_t routeCount,
    N60SameDeviceOutputMap* mapOut
) {
    if (mapOut == nullptr) return false;
    std::memset(mapOut, 0, sizeof(*mapOut));
    if (physicalChannelCount == 0u || routes == nullptr || routeCount < 2u
        || routeCount > N60_SPEAKER_OUTPUT_MAX_ROUTES) {
        return false;
    }
    for (uint32_t index = 0; index < routeCount; ++index) {
        const N60SpeakerOutputRouteDescriptor route = routes[index];
        if (!busIsValid(route.bus) || route.physicalChannelIndex >= physicalChannelCount) return false;
        for (uint32_t previous = 0; previous < index; ++previous) {
            if (routes[previous].physicalChannelIndex == route.physicalChannelIndex) return false;
        }
        mapOut->routes[index] = route;
    }
    mapOut->physicalChannelCount = physicalChannelCount;
    mapOut->routeCount = routeCount;
    mapOut->valid = true;
    return true;
}

bool N60SameDeviceOutputMapValueForChannel(
    const N60SameDeviceOutputMap* map,
    const N60SpeakerBusFrame* frame,
    uint32_t physicalChannelIndex,
    float* valueOut
) N60_HOST_EFFECTS {
    if (valueOut == nullptr) return false;
    *valueOut = 0.0f;
    if (map == nullptr || frame == nullptr || !map->valid || physicalChannelIndex >= map->physicalChannelCount) {
        return false;
    }
    for (uint32_t index = 0; index < map->routeCount; ++index) {
        if (map->routes[index].physicalChannelIndex == physicalChannelIndex) {
            *valueOut = N60SpeakerBusFrameGet(frame, map->routes[index].bus);
            return true;
        }
    }
    return true;
}

bool N60SameDeviceOutputMapWriteFrame(
    const N60SameDeviceOutputMap* map,
    const N60SpeakerBusFrame* frame,
    const N60OutputBuffer* buffers,
    uint32_t bufferCount,
    uint32_t frameIndex
) N60_HOST_EFFECTS {
    if (map == nullptr || frame == nullptr || buffers == nullptr || !map->valid || bufferCount == 0u) return false;

    uint64_t flattenedChannelCount = 0;
    for (uint32_t bufferIndex = 0; bufferIndex < bufferCount; ++bufferIndex) {
        if (!frameIsAddressable(buffers[bufferIndex], frameIndex)) return false;
        flattenedChannelCount += buffers[bufferIndex].channels;
    }
    if (flattenedChannelCount < map->physicalChannelCount) return false;

    // Silence every channel of this frame before routing so unassigned hardware channels never keep stale samples.
    for (uint32_t bufferIndex = 0; bufferIndex < bufferCount; ++bufferIndex) {
        float* samples = static_cast<float*>(buffers[bufferIndex].data);
        const uint64_t base = static_cast<uint64_t>(frameIndex) * buffers[bufferIndex].channels;
        for (uint32_t localChannel = 0; localChannel < buffers[bufferIndex].channels; ++localChannel) {
            samples[base + localChannel] = 0.0f;
        }
    }

    for (uint32_t routeIndex = 0; routeIndex < map->routeCount; ++routeIndex) {
        const N60SpeakerOutputRouteDescriptor route = map->routes[routeIndex];
        uint32_t remainingChannel = route.physicalChannelIndex;
        for (uint32_t bufferIndex = 0; bufferIndex < bufferCount; ++bufferIndex) {
            const N60OutputBuffer& buffer = buffers[bufferIndex];
            if (remainingChannel < buffer.channels) {
                float* samples = static_cast<float*>(buffer.data);
                samples[static_cast<uint64_t>(frameIndex) * buffer.channels + remainingChannel] =
                    N60SpeakerBusFrameGet(frame, route.bus);
                break;
            }
            remainingChannel -= buffer.channels;
        }
    }
    return true;
}

}  // extern "C"
