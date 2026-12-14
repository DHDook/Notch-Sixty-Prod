// E20 S11: the block forms of the same-device multi-output path (N60SpeakerBusSplitterProcessBlock,
// N60SpeakerDriverProcessingRuntimeProcessBlock, N60SameDeviceOutputMapWriteBusBlocks) against the per-frame forms they
// replace. The block forms run each filter section over a whole tile, so the claim is bit-identical output, tested for the
// three crossover modes (mains+sub with phase alignment, polarity and gain; bi-amp; tri-amp with 48 dB topologies), a driver
// chain with EQ, integer and fractional delay, trim, polarity and a limiter, at the eight standard rates, tile sizes
// 1, 3, 127, 128, 129 and 300, with a NaN/Inf burst and out-of-range peaks in the input.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/biquad.h"
#include "n60/speaker_bus_splitter.h"
#include "n60/speaker_driver_processing.h"
#include "n60/speaker_output_map.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

namespace {

const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
const uint32_t kTiles[] = {1, 3, 127, 128, 129, 300};

struct Rng {
    uint64_t s = 99;
    float next() {
        s = s * 6364136223846793005ull + 1442695040888963407ull;
        return static_cast<float>(static_cast<int32_t>(s >> 33)) / 1073741824.0f - 1.0f;
    }
};

bool sameBits(float a, float b) { return std::memcmp(&a, &b, sizeof a) == 0; }

N60SpeakerDriverProcessingSnapshot driverSnapshot(double rate, bool withDelay) {
    N60SpeakerDriverProcessingSnapshot snap = N60SpeakerDriverProcessingSnapshotMakeBypassed();
    snap.valid = true;
    snap.enabled = true;
    for (uint32_t bus = 0; bus < N60_SPEAKER_DRIVER_BUS_COUNT; ++bus) {
        if (bus % 3 == 1) continue;  // some buses stay disabled
        N60BiquadCoefficients eq[3];
        const uint32_t sections = bus % 4;  // 0 to 3 sections
        for (uint32_t k = 0; k < sections; ++k)
            N60BiquadDesign(k == 1 ? N60BiquadFilterTypeHighShelf : N60BiquadFilterTypePeaking, rate, 120.0 * (k + 1) * (bus + 1), 3.0 - k, 1.1, &eq[k]);
        const uint32_t delay = withDelay ? 5 + bus * 3 : 0;
        N60SpeakerDriverProcessingSnapshotSetBus(&snap, bus, true, eq, sections, 0.8f, bus % 2 == 0, delay, withDelay ? 0.35f : 0.0f,
                                                 bus % 2 == 1, 0.5f, std::exp(-1.0f / (0.050f * static_cast<float>(rate))));
    }
    return snap;
}

void runCase(double rate, N60SpeakerCrossoverMode mode, bool alignment, bool tri48, bool withDelay) {
    N60SpeakerBusSplitterSnapshot ss;
    if (!N60SpeakerBusSplitterSnapshotMake(rate, mode, 80.0, N60CrossoverTopologyLinkwitzRiley24, 2000.0,
                                           tri48 ? N60CrossoverTopologyLinkwitzRiley48 : N60CrossoverTopologyLinkwitzRiley24, 0.9f, alignment,
                                           alignment, 70.0, 0.707, &ss)) { CHECK(false, "snapshot at %.0f", rate); return; }
    for (uint32_t tile : kTiles) {
        // Per-frame reference and block runtime, both starting from zero state.
        static N60SpeakerBusSplitterRuntime refS, blkS;
        static N60SpeakerDriverProcessingRuntime refD, blkD;
        std::memset(&refS, 0, sizeof refS); std::memset(&blkS, 0, sizeof blkS);
        std::memset(&refD, 0, sizeof refD); std::memset(&blkD, 0, sizeof blkD);
        refS.snapshot = ss; blkS.snapshot = ss;
        const N60SpeakerDriverProcessingSnapshot ds = driverSnapshot(rate, withDelay);
        CHECK(N60SpeakerDriverProcessingRuntimeConfigure(&refD, ds) && N60SpeakerDriverProcessingRuntimeConfigure(&blkD, ds), "driver configure");
        Rng rng;
        const uint32_t total = 1500;
        std::vector<float> L(total), R(total);
        for (uint32_t i = 0; i < total; ++i) {
            L[i] = 0.9f * rng.next() + 1.5f * std::sin(6.2831853f * 60.0f * static_cast<float>(i) / static_cast<float>(rate));
            R[i] = 0.9f * rng.next();
        }
        // Non-finite burst and an over-range peak part-way through (the splitter and chain heal or zero them identically).
        L[700] = NAN; R[701] = INFINITY; L[702] = -INFINITY; R[1300] = 6.0f;
        std::vector<float> bus(N60_SPLITTER_BUS_COUNT * static_cast<size_t>(tile));
        long mismatches = 0;
        for (uint32_t at = 0; at < total; at += tile) {
            const uint32_t n = total - at < tile ? total - at : tile;
            float *planes[N60_SPLITTER_BUS_COUNT];
            for (uint32_t b = 0; b < N60_SPLITTER_BUS_COUNT; ++b) planes[b] = bus.data() + static_cast<size_t>(b) * tile;
            N60SpeakerBusSplitterProcessBlock(&blkS, L.data() + at, R.data() + at, n, planes);
            N60SpeakerDriverProcessingRuntimeProcessBlock(&blkD, planes, n);
            for (uint32_t i = 0; i < n; ++i) {
                float v[N60_SPLITTER_BUS_COUNT];
                N60SpeakerBusSplitterProcess(&refS, L[at + i], R[at + i], v);
                N60SpeakerDriverProcessingRuntimeProcessValues(&refD, v);
                for (uint32_t b = 0; b < N60_SPLITTER_BUS_COUNT; ++b)
                    if (!sameBits(v[b], planes[b][i])) ++mismatches;
            }
        }
        CHECK(mismatches == 0, "rate %.0f mode %d align %d tri48 %d delay %d tile %u: %ld bus samples differ", rate, static_cast<int>(mode), alignment,
              tri48, withDelay, tile, mismatches);
    }
}

void checkWrite() {
    // The structure-of-arrays tile write equals the array-of-structures tile write, on interleaved and split buffer layouts.
    const N60SpeakerOutputRouteDescriptor routes[4] = {{N60SpeakerOutputBusLeftHigh, 0}, {N60SpeakerOutputBusRightHigh, 1},
                                                      {N60SpeakerOutputBusSubMono, 4}, {N60SpeakerOutputBusLeftLow, 3}};
    N60SameDeviceOutputMap map;
    CHECK(N60SameDeviceOutputMapCompile(5, routes, 4, &map), "compile");
    const uint32_t frames = 37, first = 11, total = 64;
    std::vector<N60SpeakerBusFrame> aos(frames);
    std::vector<float> soa(N60SpeakerOutputBusCount * static_cast<size_t>(frames));
    Rng rng;
    for (uint32_t f = 0; f < frames; ++f)
        for (uint32_t b = 0; b < N60SpeakerOutputBusCount; ++b) { const float v = rng.next(); aos[f].values[b] = v; soa[b * frames + f] = v; }
    const float *planes[N60SpeakerOutputBusCount];
    for (uint32_t b = 0; b < N60SpeakerOutputBusCount; ++b) planes[b] = soa.data() + static_cast<size_t>(b) * frames;
    for (int layout = 0; layout < 2; ++layout) {
        std::vector<float> a0(total * 5, 9.0f), a1(total * 2, 9.0f), b0(total * 5, 9.0f), b1(total * 2, 9.0f);
        const uint32_t count = layout == 0 ? 1u : 2u;
        N60OutputBuffer bufA[2], bufB[2];
        if (layout == 0) { bufA[0] = {5, total * 5 * 4, a0.data()}; bufB[0] = {5, total * 5 * 4, b0.data()}; }
        else { bufA[0] = {3, total * 3 * 4, a0.data()}; bufA[1] = {2, total * 2 * 4, a1.data()}; bufB[0] = {3, total * 3 * 4, b0.data()}; bufB[1] = {2, total * 2 * 4, b1.data()}; }
        CHECK(N60SameDeviceOutputMapWriteFrames(&map, aos.data(), frames, bufA, count, first), "aos write");
        CHECK(N60SameDeviceOutputMapWriteBusBlocks(&map, planes, frames, bufB, count, first), "soa write");
        CHECK(a0 == b0 && a1 == b1, "layout %d: soa write differs from the aos write", layout);
        CHECK(!N60SameDeviceOutputMapWriteBusBlocks(&map, planes, frames, bufB, count, total - frames + 1u), "tile past the end refused");
    }
}

}  // namespace

int main() {
    for (double rate : kRates) {
        runCase(rate, N60SpeakerCrossoverModeMainsSub, false, false, false);
        runCase(rate, N60SpeakerCrossoverModeMainsSub, true, false, true);
        runCase(rate, N60SpeakerCrossoverModeBiAmp, false, false, true);
        runCase(rate, N60SpeakerCrossoverModeTriAmp, false, false, false);
        runCase(rate, N60SpeakerCrossoverModeTriAmp, true, true, true);
    }
    checkWrite();
    if (failures != 0) { std::fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    std::puts("speaker bus block ok");
    return 0;
}
