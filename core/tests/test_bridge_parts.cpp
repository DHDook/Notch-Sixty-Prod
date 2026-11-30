// E21 S12 part 4 (G34): the stereo bridge's same-device output map, capture rings and start gate, now core C++.
// Behavioural checks: map compile and layout-independent writes, ring partial/whole-or-none recording with drop counters,
// wrap-around reads (two planes, anchors), and the gate open, re-arm and fade-latch policy. Sample rate does not enter
// (everything counts frames), so the run covers the eight standard rates by block size: one block of a rate's 10 ms.
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/capture_ring.h"
#include "n60/output_gate.h"
#include "n60/speaker_output_map.h"

namespace {
int failures = 0;
void check(bool ok, const char* what) {
    if (!ok) { std::fprintf(stderr, "FAIL %s\n", what); ++failures; }
}

void testMap() {
    const N60SpeakerOutputRouteDescriptor routes[3] = {
        {N60SpeakerOutputBusLeftFullRange, 0u}, {N60SpeakerOutputBusRightFullRange, 3u}, {N60SpeakerOutputBusSubMono, 4u}};
    N60SameDeviceOutputMap map;
    check(N60SameDeviceOutputMapCompile(5u, routes, 3u, &map) && map.valid, "compile");
    N60SameDeviceOutputMap bad;
    const N60SpeakerOutputRouteDescriptor dup[2] = {{N60SpeakerOutputBusLeftFullRange, 1u}, {N60SpeakerOutputBusRightFullRange, 1u}};
    check(!N60SameDeviceOutputMapCompile(5u, dup, 2u, &bad) && !bad.valid, "duplicate channel refused");
    const N60SpeakerOutputRouteDescriptor oob[2] = {{N60SpeakerOutputBusLeftFullRange, 0u}, {N60SpeakerOutputBusRightFullRange, 5u}};
    check(!N60SameDeviceOutputMapCompile(5u, oob, 2u, &bad), "out-of-range channel refused");
    check(!N60SameDeviceOutputMapCompile(5u, routes, 1u, &bad), "single route refused");

    N60SpeakerBusFrame frame = N60SpeakerBusFrameMakeSilence();
    check(N60SpeakerBusFrameSet(&frame, N60SpeakerOutputBusLeftFullRange, 0.25f), "set");
    check(N60SpeakerBusFrameSet(&frame, N60SpeakerOutputBusRightFullRange, -0.5f), "set");
    check(N60SpeakerBusFrameSet(&frame, N60SpeakerOutputBusSubMono, 0.75f), "set");
    check(!N60SpeakerBusFrameSet(&frame, N60SpeakerOutputBusCount, 1.0f), "invalid bus refused");
    float value = -1.0f;
    check(N60SameDeviceOutputMapValueForChannel(&map, &frame, 3u, &value) && value == -0.5f, "value for channel 3");
    check(N60SameDeviceOutputMapValueForChannel(&map, &frame, 2u, &value) && value == 0.0f, "unmapped channel is silent");
    check(!N60SameDeviceOutputMapValueForChannel(&map, &frame, 5u, &value), "channel past count");

    // One interleaved 5-channel buffer, and the same layout as 2 + 3 channel buffers: identical samples.
    std::vector<float> whole(5u * 4u, 9.0f), partA(2u * 4u, 9.0f), partB(3u * 4u, 9.0f);
    const N60OutputBuffer one[1] = {{5u, 5u * 4u * 4u, whole.data()}};
    const N60OutputBuffer two[2] = {{2u, 2u * 4u * 4u, partA.data()}, {3u, 3u * 4u * 4u, partB.data()}};
    check(N60SameDeviceOutputMapWriteFrame(&map, &frame, one, 1u, 2u), "write one buffer");
    check(N60SameDeviceOutputMapWriteFrame(&map, &frame, two, 2u, 2u), "write two buffers");
    const float expected[5] = {0.25f, 0.0f, 0.0f, -0.5f, 0.75f};
    for (uint32_t c = 0; c < 5u; ++c) {
        check(whole[2u * 5u + c] == expected[c], "interleaved value");
        const float split = c < 2u ? partA[2u * 2u + c] : partB[2u * 3u + (c - 2u)];
        check(split == expected[c], "split-buffer value");
    }
    check(whole[0] == 9.0f && whole[5] == 9.0f, "other frames untouched");
    check(!N60SameDeviceOutputMapWriteFrame(&map, &frame, one, 1u, 4u), "frame past buffer end refused");
    const N60OutputBuffer narrow[1] = {{4u, 4u * 4u * 4u, whole.data()}};
    check(!N60SameDeviceOutputMapWriteFrame(&map, &frame, narrow, 1u, 0u), "too few channels refused");
    check(!N60SameDeviceOutputMapWriteFrame(&map, &frame, nullptr, 0u, 0u), "no buffers refused");
}

struct Pair { float a, b; };

void testRing(double rate) {
    const uint32_t cap = 1024u;
    const uint32_t block = static_cast<uint32_t>(rate * 0.010);  // 10 ms of this rate
    N60CaptureRing* ring = N60CaptureRingCreate(cap, sizeof(Pair), 1u, 0u);
    check(ring != nullptr, "create");
    check(N60CaptureRingCreate(1000u, 8u, 1u, 0u) == nullptr, "non power of two refused");
    uint64_t sent = 0, got = 0;
    float nextRead = 0.0f;
    N60CaptureRingSetDemand(ring, 1u);
    for (int round = 0; round < 40; ++round) {
        N60CaptureRingWriter w;
        N60CaptureRingBeginWrite(ring, block, &w);
        for (uint32_t i = 0; i < w.framesToWrite; ++i) {
            *static_cast<Pair*>(N60CaptureRingWriterSlot(&w, 0u)) = Pair{static_cast<float>(sent + i), 0.0f};
            N60CaptureRingWriterAdvance(&w);
        }
        N60CaptureRingCommit(ring, &w, block, 0u, 0u);
        sent += w.framesToWrite;
        if (round % 2 == 1) {  // the reader drains in odd-sized pieces, so reads cross the wrap point
            std::vector<Pair> out(300u);
            for (int k = 0; k < 3; ++k) {
                const uint32_t n = N60CaptureRingRead(ring, out.data(), nullptr, 300u);
                for (uint32_t i = 0; i < n; ++i, nextRead += 1.0f) check(out[i].a == nextRead, "ring order");
                got += n;
            }
        }
    }
    N60CaptureRingSnapshot snap;
    N60CaptureRingGetSnapshot(ring, &snap);
    check(snap.capturedFrames == sent, "captured counts what fit");
    check(snap.capturedFrames + snap.droppedFrames == 40u * block, "captured + dropped = offered");
    check(snap.availableFrames == sent - got, "available");
    N60CaptureRingDiscard(ring);
    N60CaptureRingGetSnapshot(ring, &snap);
    check(snap.availableFrames == 0u, "discard empties");
    check(N60CaptureRingExchangeDemand(ring, 0u) == 1u && N60CaptureRingDemand(ring) == 0u, "demand exchange");
    N60CaptureRingReset(ring);
    N60CaptureRingGetSnapshot(ring, &snap);
    check(snap.capturedFrames == 0u && snap.droppedFrames == 0u, "reset clears counters");
    N60CaptureRingDestroy(ring);
}

void testAnchoredRing() {
    const uint32_t cap = 256u, anchors = 4u;
    N60CaptureRing* ring = N60CaptureRingCreate(cap, sizeof(Pair), 2u, anchors);
    check(ring != nullptr, "anchored create");
    uint64_t sent = 0;
    for (uint32_t cb = 0; cb < 3u; ++cb) {
        N60CaptureRingWriter w;
        N60CaptureRingBeginWrite(ring, 100u, &w);
        check(w.framesToWrite == (cb < 2u ? 100u : 0u), cb < 2u ? "whole block fits" : "block that does not fit is dropped whole");
        for (uint32_t i = 0; i < w.framesToWrite; ++i) {
            *static_cast<Pair*>(N60CaptureRingWriterSlot(&w, 0u)) = Pair{static_cast<float>(sent + i), 1.0f};
            *static_cast<Pair*>(N60CaptureRingWriterSlot(&w, 1u)) = Pair{-static_cast<float>(sent + i), 2.0f};
            N60CaptureRingWriterAdvance(&w);
        }
        N60CaptureRingCommit(ring, &w, 100u, 1000u + cb, 7u);
        sent += w.framesToWrite;
    }
    N60CaptureRingSnapshot snap;
    N60CaptureRingGetSnapshot(ring, &snap);
    check(snap.capturedFrames == 200u && snap.droppedFrames == 100u && snap.droppedAnchors == 1u, "anchored counters");
    check(snap.availableFrames == 200u && snap.availableAnchors == 2u, "anchored availability");
    N60CaptureRingAnchor a[4];
    check(N60CaptureRingReadAnchors(ring, a, 4u) == 2u, "two anchors");
    check(a[0].firstFrameIndex == 0u && a[0].frames == 100u && a[0].outputHostTime == 1000u && a[0].reserved == 7u, "anchor 0");
    check(a[1].firstFrameIndex == 100u && a[1].outputHostTime == 1001u, "anchor 1");
    std::vector<Pair> total(256u), ff(256u);
    check(N60CaptureRingRead(ring, total.data(), ff.data(), 256u) == 200u, "read both planes");
    check(total[150].a == 150.0f && ff[150].a == -150.0f, "planes share indices");
    // A callback after a full drain lands across the wrap point and still reads back in order.
    N60CaptureRingWriter w;
    N60CaptureRingBeginWrite(ring, 100u, &w);
    for (uint32_t i = 0; i < w.framesToWrite; ++i) {
        *static_cast<Pair*>(N60CaptureRingWriterSlot(&w, 0u)) = Pair{500.0f + static_cast<float>(i), 0.0f};
        *static_cast<Pair*>(N60CaptureRingWriterSlot(&w, 1u)) = Pair{-500.0f - static_cast<float>(i), 0.0f};
        N60CaptureRingWriterAdvance(&w);
    }
    N60CaptureRingCommit(ring, &w, 100u, 0u, 0u);
    check(N60CaptureRingRead(ring, total.data(), ff.data(), 256u) == 100u, "wrapped read");
    check(total[0].a == 500.0f && total[99].a == 599.0f && ff[99].a == -599.0f, "wrapped order");
    N60CaptureRingDestroy(ring);
}

void testGate() {
    N60OutputGate* gate = N60OutputGateCreate();
    check(gate != nullptr && N60OutputGateIsOpen(gate), "new gate is open");
    N60OutputGateConfigure(gate, 2048u, 480u);
    check(!N60OutputGateIsOpen(gate) && N60OutputGateFadeInFrames(gate) == 480u, "configured closed");
    check(!N60OutputGateEvaluate(gate, 2047u, 256u, false), "below minimum stays closed");
    check(!N60OutputGateEvaluate(gate, 2048u, 4096u, false), "matched rate also needs a whole block");
    check(N60OutputGateEvaluate(gate, 2048u, 4096u, true), "adaptive opens at the minimum");
    n60_host_fade fade = {};
    N60OutputGateLatchFade(gate, &fade);
    check(fade.totalFrames == 480u && fade.remainingFrames == 480u && fade.appliedCommandSequence != 0u, "fade latched");
    fade.remainingFrames = 100u;
    N60OutputGateLatchFade(gate, &fade);
    check(fade.remainingFrames == 100u, "same command is not re-applied");
    N60OutputGateRearm(gate, &fade);
    check(!N60OutputGateIsOpen(gate) && fade.remainingFrames == 480u && fade.totalFrames == 480u, "rearm closes and restarts the fade");
    check(N60OutputGateEvaluate(gate, 3000u, 256u, false), "reopens after re-prime");
    N60OutputGateConfigure(gate, 0u, 0u);
    check(N60OutputGateIsOpen(gate), "zero minimum leaves it open");
    N60OutputGateConfigure(gate, 100u, 0u);
    N60OutputGateReset(gate);
    check(N60OutputGateIsOpen(gate) && N60OutputGateFadeInFrames(gate) == 0u, "reset");
    N60OutputGateDestroy(gate);
}
}  // namespace

int main() {
    testMap();
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) testRing(rate);
    testAnchoredRing();
    testGate();
    if (failures == 0) std::puts("bridge parts: ok");
    return failures == 0 ? 0 : 1;
}
