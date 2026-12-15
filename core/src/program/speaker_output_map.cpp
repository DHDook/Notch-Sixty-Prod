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

namespace {

// Shared tile write: valueAt(bus, frame) gives the bus value of a frame in the tile.
template <class ValueAt>
bool writeTile(const N60SameDeviceOutputMap* map, uint32_t frameCount, const N60OutputBuffer* buffers, uint32_t bufferCount,
               uint32_t firstFrameIndex, ValueAt valueAt) {
    if (map == nullptr || buffers == nullptr || !map->valid || bufferCount == 0u) return false;
    if (frameCount == 0u) return true;
    const uint64_t lastFrameIndex = static_cast<uint64_t>(firstFrameIndex) + frameCount - 1u;
    if (lastFrameIndex > 0xFFFFFFFFull) return false;

    // One validation for the whole tile: the last frame is addressable in every buffer, so all of them are.
    uint64_t flattenedChannelCount = 0;
    for (uint32_t bufferIndex = 0; bufferIndex < bufferCount; ++bufferIndex) {
        if (!frameIsAddressable(buffers[bufferIndex], static_cast<uint32_t>(lastFrameIndex))) return false;
        flattenedChannelCount += buffers[bufferIndex].channels;
    }
    if (flattenedChannelCount < map->physicalChannelCount) return false;

    // Resolve each route to its (buffer, channel) once; the routes are compiled, so the buses are valid.
    uint32_t routeBuffer[N60_SPEAKER_OUTPUT_MAX_ROUTES];
    uint32_t routeChannel[N60_SPEAKER_OUTPUT_MAX_ROUTES];
    const uint32_t routeCount = map->routeCount < N60_SPEAKER_OUTPUT_MAX_ROUTES ? map->routeCount
                                                                                 : N60_SPEAKER_OUTPUT_MAX_ROUTES;
    for (uint32_t routeIndex = 0; routeIndex < routeCount; ++routeIndex) {
        uint32_t remaining = map->routes[routeIndex].physicalChannelIndex;
        uint32_t found = bufferCount;
        for (uint32_t bufferIndex = 0; bufferIndex < bufferCount; ++bufferIndex) {
            if (remaining < buffers[bufferIndex].channels) {
                found = bufferIndex;
                break;
            }
            remaining -= buffers[bufferIndex].channels;
        }
        routeBuffer[routeIndex] = found;
        routeChannel[routeIndex] = remaining;
    }

    for (uint32_t bufferIndex = 0; bufferIndex < bufferCount; ++bufferIndex) {
        const uint32_t channels = buffers[bufferIndex].channels;
        float* samples = static_cast<float*>(buffers[bufferIndex].data) + static_cast<uint64_t>(firstFrameIndex) * channels;
        // Silence every channel of the tile first so unassigned hardware channels never keep stale samples.
        for (uint64_t index = 0; index < static_cast<uint64_t>(frameCount) * channels; ++index) samples[index] = 0.0f;
        for (uint32_t routeIndex = 0; routeIndex < routeCount; ++routeIndex) {
            if (routeBuffer[routeIndex] != bufferIndex) continue;
            const uint32_t bus = static_cast<uint32_t>(map->routes[routeIndex].bus);
            float* dst = samples + routeChannel[routeIndex];
            for (uint32_t frame = 0; frame < frameCount; ++frame) dst[static_cast<uint64_t>(frame) * channels] = valueAt(bus, frame);
        }
    }
    return true;
}

}  // namespace

extern "C" {

bool N60SameDeviceOutputMapWriteFrames(
    const N60SameDeviceOutputMap* map,
    const N60SpeakerBusFrame* frames,
    uint32_t frameCount,
    const N60OutputBuffer* buffers,
    uint32_t bufferCount,
    uint32_t firstFrameIndex
) N60_HOST_EFFECTS {
    if (frames == nullptr) return false;
    return writeTile(map, frameCount, buffers, bufferCount, firstFrameIndex,
                     [frames](uint32_t bus, uint32_t frame) { return frames[frame].values[bus]; });
}

bool N60SameDeviceOutputMapWriteBusBlocks(
    const N60SameDeviceOutputMap* map,
    const float* const* busSamples,
    uint32_t frameCount,
    const N60OutputBuffer* buffers,
    uint32_t bufferCount,
    uint32_t firstFrameIndex
) N60_HOST_EFFECTS {
    if (busSamples == nullptr) return false;
    return writeTile(map, frameCount, buffers, bufferCount, firstFrameIndex,
                     [busSamples](uint32_t bus, uint32_t frame) { return busSamples[bus][frame]; });
}

void N60RouteMeterAccumulate(
    N60RouteMeterAccumulator* accumulator,
    const N60SameDeviceOutputMap* map,
    const N60SpeakerBusFrame* frame
) N60_HOST_EFFECTS {
    if (accumulator == nullptr || map == nullptr || frame == nullptr || !map->valid) return;
    for (uint32_t route = 0; route < map->routeCount && route < N60_SPEAKER_OUTPUT_MAX_ROUTES; ++route) {
        const float value = N60SpeakerBusFrameGet(frame, map->routes[route].bus);
        if (!(value == value)) continue;  // NaN: not metered
        n60_block_meter_add(&accumulator->peak[route], &accumulator->squareSum[route], &accumulator->overRange[route], value);
    }
}

void N60RouteMeterAccumulateBlock(
    N60RouteMeterAccumulator* accumulator,
    const N60SameDeviceOutputMap* map,
    const float* const* busSamples,
    uint32_t frameCount
) N60_HOST_EFFECTS {
    if (accumulator == nullptr || map == nullptr || busSamples == nullptr || !map->valid) return;
    for (uint32_t route = 0; route < map->routeCount && route < N60_SPEAKER_OUTPUT_MAX_ROUTES; ++route) {
        const float* samples = busSamples[static_cast<uint32_t>(map->routes[route].bus)];
        float peak = accumulator->peak[route];
        double squareSum = accumulator->squareSum[route];
        uint64_t overRange = accumulator->overRange[route];
        for (uint32_t i = 0; i < frameCount; ++i) {
            const float value = samples[i];
            if (!(value == value)) continue;  // NaN: not metered
            n60_block_meter_add(&peak, &squareSum, &overRange, value);
        }
        accumulator->peak[route] = peak;
        accumulator->squareSum[route] = squareSum;
        accumulator->overRange[route] = overRange;
    }
}

}  // extern "C"
