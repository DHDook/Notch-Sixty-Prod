// E26 S7b1 (G1): the host feed for the anti-noise lanes (N60AncLaneFeed), at the eight standard rates.
//  1. Lanes: with a steady tonal snapshot, the left, right and sub lanes equal an independent offline render of the
//     same anti-noise through the shared production splitter (N60SpeakerBusSplitterProcess) within 1e-6.
//     Limit: N60SpeakerBusRenderFeed itself links CoreAudio and cannot be built here; it calls the same function.
//  2. Safety: exactly zero while disarmed, while armed without a lease, with an expired lease and after Disarm.
//  3. Lease expiry and Disarm silence the lanes within 20 ms (plus one block).
//  4. The default fade-in is a 3 s linear ramp.
//  5. Reset clears the arm, the lease and the history, and keeps the snapshot.
//  6. Programme and spare channels pass through untouched; a wrong channel count is refused and counted.
//  7. The live feed-forward path plays only while armed with a lease, and consumes the reference ring.
//  8. The realtime call allocates nothing.
//  9. E23 G126: the quiescence query the graph's idle path asks.
#include <atomic>
#include <cmath>
#include <limits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <vector>

#include "n60/anc_lane_feed.h"

static std::atomic<bool> armedCount{false};
static std::atomic<long> allocs{0};
static void *countedAlloc(std::size_t n) {
    if (armedCount.load()) allocs.fetch_add(1);
    return std::malloc(n ? n : 1);
}
static void countedFree(void *p) {
    if (p != nullptr && armedCount.load()) allocs.fetch_add(1);
    std::free(p);
}
void *operator new(std::size_t n) { return countedAlloc(n); }
void *operator new[](std::size_t n) { return countedAlloc(n); }
void *operator new(std::size_t n, const std::nothrow_t &) noexcept { return countedAlloc(n); }
void *operator new[](std::size_t n, const std::nothrow_t &) noexcept { return countedAlloc(n); }
void operator delete(void *p) noexcept { countedFree(p); }
void operator delete[](void *p) noexcept { countedFree(p); }
void operator delete(void *p, std::size_t) noexcept { countedFree(p); }
void operator delete[](void *p, std::size_t) noexcept { countedFree(p); }

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const uint32_t kBlock = 480;
static const uint32_t kChannels = 6;  // 0 programme L, 1 programme R, 2 source L, 3 source R, 4 source sub, 5 spare

struct Rig {
    N60AncLaneFeed *feed = nullptr;
    double rate = 0.0;
    N60ActiveQuietZoneSnapshot tonal;
    N60SpeakerBusSplitterSnapshot splitter;
    std::vector<float> lanes[kChannels];
    std::vector<float> inLanes[kChannels];
    const float *inPtr[kChannels];
    float *outPtr[kChannels];
};

static bool makeSnapshots(Rig &r, bool withTone) {
    if (!N60SpeakerBusSplitterSnapshotMake(r.rate, N60SpeakerCrossoverModeMainsSub, 80.0,
                                           N60CrossoverTopologyLinkwitzRiley24, 2000.0,
                                           N60CrossoverTopologyLinkwitzRiley24, 1.0f, false, false, 80.0, 0.707,
                                           &r.splitter)) {
        return false;
    }
    r.tonal = N60ActiveQuietZoneSnapshotMakeBypassed();
    if (withTone) {
        N60ActiveQuietZoneToneSnapshot t[1] = {};
        t[0].frequencyHz = 60.0;
        t[0].leftReal = 0.05f;
        t[0].rightReal = 0.05f;
        if (!N60ActiveQuietZoneSnapshotSet(&r.tonal, t, 1u, 64u, r.rate, true)) return false;
        r.tonal.armGeneration = 1;
    }
    return true;
}

static bool rigInit(Rig &r, double rate, bool withTone, bool feedForward, double fadeIn) {
    r.rate = rate;
    if (!makeSnapshots(r, withTone)) return false;
    N60AncLaneFeedConfig c = {};
    c.sampleRate = rate;
    c.maxBlockFrames = 4096;
    c.channels = kChannels;
    c.programmeLeft = 0;
    c.programmeRight = 1;
    c.sourceLeft = 2;
    c.sourceRight = 3;
    c.sourceSub = 4;
    c.splitter = r.splitter;
    c.peakLimit = 1.0f;
    c.fadeInSeconds = fadeIn;
    c.feedForward = feedForward;
    r.feed = N60AncLaneFeedCreate(&c);
    if (r.feed == nullptr) return false;
    for (uint32_t ch = 0; ch < kChannels; ++ch) {
        r.lanes[ch].assign(kBlock, 0.0f);
        r.inLanes[ch].assign(kBlock, 0.0f);
        r.inPtr[ch] = r.inLanes[ch].data();
        r.outPtr[ch] = r.lanes[ch].data();
    }
    if (withTone) N60AncLaneFeedSetTonalSnapshot(r.feed, &r.tonal);
    return true;
}

static int block(Rig &r) {
    return N60AncLaneFeedProcess(r.feed, r.inPtr, r.outPtr, kChannels, kBlock);
}

static double peakOf(const std::vector<float> &v) {
    double p = 0.0;
    for (float x : v) p = std::fmax(p, std::fabs(x));
    return p;
}
static double sourcePeak(const Rig &r) {
    return std::fmax(peakOf(r.lanes[2]), std::fmax(peakOf(r.lanes[3]), peakOf(r.lanes[4])));
}
static bool sourcesExactlyZero(const Rig &r) {
    for (uint32_t ch = 2; ch <= 4; ++ch) {
        for (float x : r.lanes[ch]) if (x != 0.0f) return false;
    }
    return true;
}
static void runFrames(Rig &r, uint64_t frames) {
    for (uint64_t done = 0; done < frames; done += kBlock) block(r);
}

// E6 S12h part 2b: direct-stereo mode (no splitter, no sub lane) and the inner processor.
static int innerScaleHalf(void *, const float *const *in, float *const *out, uint32_t channels, uint32_t frames) {
    if (channels != 2) return 0;
    for (uint32_t ch = 0; ch < 2; ++ch)
        for (uint32_t i = 0; i < frames; ++i) out[ch][i] = in[ch][i] * 0.5f;
    return 1;
}

static void directStereoTests() {
    for (double rate : kRates) {
        Rig r;
        r.rate = rate;
        CHECK(makeSnapshots(r, true), "snapshots at %.0f", rate);
        N60AncLaneFeedConfig c = {};
        c.sampleRate = rate;
        c.maxBlockFrames = 4096;
        c.channels = 5;  // two programme lanes, two sources, one spare (the error lane)
        c.programmeLeft = 0; c.programmeRight = 1; c.sourceLeft = 2; c.sourceRight = 3;
        c.peakLimit = 1.0f; c.fadeInSeconds = 0.05; c.directStereo = true;
        CHECK(N60AncLaneFeedConfigIsValid(&c), "direct config rejected at %.0f", rate);
        N60AncLaneFeedConfig bad = c; bad.channels = 3;
        CHECK(!N60AncLaneFeedConfigIsValid(&bad), "direct config with 3 channels accepted");
        bad = c; bad.sourceRight = bad.sourceLeft;
        CHECK(!N60AncLaneFeedConfigIsValid(&bad), "duplicate lanes accepted");
        r.feed = N60AncLaneFeedCreate(&c);
        CHECK(r.feed != nullptr, "direct feed create at %.0f", rate);
        if (r.feed == nullptr) continue;
        const uint32_t ch = 5;
        std::vector<float> lane[5];
        const float *ip[5]; float *op[5];
        for (uint32_t k = 0; k < ch; ++k) { lane[k].assign(kBlock, 0.0f); ip[k] = lane[k].data(); op[k] = lane[k].data(); }
        N60AncLaneFeedSetTonalSnapshot(r.feed, &r.tonal);
        N60AncLaneFeedSetTapDemand(r.feed, N60AncLaneFeedTapQuietZone, true);
        // Zero until armed with a lease.
        for (int i = 0; i < 20; ++i) {
            CHECK(N60AncLaneFeedProcess(r.feed, ip, op, ch, kBlock) == 1, "direct process");
            for (uint32_t k = 2; k <= 3; ++k) for (float x : lane[k]) CHECK(x == 0.0f, "direct output while disarmed");
        }
        N60AncLaneFeedArm(r.feed);
        N60AncLaneFeedRenewLease(r.feed, static_cast<uint64_t>(rate * 600.0));
        N60AncLaneFeedTapDiscard(r.feed, N60AncLaneFeedTapQuietZone);
        double peak = 0.0, maxErr = 0.0;
        std::vector<N60AncLaneFeedFramePair> qz(kBlock);
        for (uint64_t done = 0; done < static_cast<uint64_t>(rate * 0.3); done += kBlock) {
            N60AncLaneFeedProcess(r.feed, ip, op, ch, kBlock);
            const uint32_t n = N60AncLaneFeedTapRead(r.feed, N60AncLaneFeedTapQuietZone, qz.data(), kBlock);
            CHECK(n == kBlock, "direct tap frames %u", n);
            for (uint32_t i = 0; i < n; ++i) {
                maxErr = std::fmax(maxErr, std::fabs(lane[2][i] - qz[i].left));
                maxErr = std::fmax(maxErr, std::fabs(lane[3][i] - qz[i].right));
                peak = std::fmax(peak, std::fabs(lane[2][i]));
            }
        }
        CHECK(peak > 1e-4, "direct feed made no anti-noise at %.0f (peak %g)", rate, peak);
        CHECK(maxErr == 0.0, "direct lanes differ from the unsplit pair by %g at %.0f", maxErr, rate);
        // Disarm silences it exactly after the 20 ms fade.
        N60AncLaneFeedDisarm(r.feed);
        for (uint64_t done = 0; done < static_cast<uint64_t>(rate * 0.1); done += kBlock) N60AncLaneFeedProcess(r.feed, ip, op, ch, kBlock);
        for (uint32_t k = 2; k <= 3; ++k) for (float x : lane[k]) CHECK(x == 0.0f, "direct output after disarm at %.0f", rate);
        // Inner processor: programme halves before the feed sees it; layout rule enforced.
        CHECK(N60AncLaneFeedSetInnerProcessor(r.feed, innerScaleHalf, nullptr), "inner refused");
        N60AncLaneFeedSetTapDemand(r.feed, N60AncLaneFeedTapAmbient, true);
        for (uint32_t i = 0; i < kBlock; ++i) { lane[0][i] = 0.4f; lane[1][i] = -0.4f; }
        N60AncLaneFeedProcess(r.feed, ip, op, ch, kBlock);
        CHECK(std::fabs(lane[0][0] - 0.2f) < 1e-7 && std::fabs(lane[1][0] + 0.2f) < 1e-7, "inner did not run in place");
        std::vector<N60AncLaneFeedFramePair> amb(kBlock);
        N60AncLaneFeedTapRead(r.feed, N60AncLaneFeedTapAmbient, amb.data(), kBlock);
        CHECK(std::fabs(amb[0].left - 0.2f) < 1e-7, "feed did not see the inner output (%g)", amb[0].left);
        // Allocation-free while processing.
        allocs.store(0); armedCount.store(true);
        for (int i = 0; i < 20; ++i) N60AncLaneFeedProcess(r.feed, ip, op, ch, kBlock);
        armedCount.store(false);
        CHECK(allocs.load() == 0, "direct process allocated %ld times", allocs.load());
        CHECK(N60AncLaneFeedSetInnerProcessor(r.feed, nullptr, nullptr), "inner clear refused");
        N60AncLaneFeedDestroy(r.feed);
    }
}

// E23 G126: N60AncLaneFeedQuiescent is 1 only when the process call would add nothing, record nothing and count nothing.
static int quiet(Rig &r) { return N60AncLaneFeedQuiescent(r.feed); }

static void quiescenceTests() {
    for (double rate : kRates) {
        const uint64_t leaseLong = static_cast<uint64_t>(rate * 600.0);
        const auto fade = static_cast<uint64_t>(rate * 0.1);
        CHECK(N60AncLaneFeedQuiescent(nullptr) == 0, "a null feed is not quiescent");
        {
            Rig r;  // the tonal snapshot is enabled here
            CHECK(rigInit(r, rate, true, false, 0.02), "rig at %.0f", rate);
            CHECK(!quiet(r), "a published snapshot not yet adopted at %.0f", rate);
            block(r);
            CHECK(!quiet(r), "an enabled snapshot (telemetry) at %.0f", rate);
            N60ActiveQuietZoneSnapshot off = N60ActiveQuietZoneSnapshotMakeBypassed();
            N60AncLaneFeedSetTonalSnapshot(r.feed, &off);
            CHECK(!quiet(r), "a fresh bypassed snapshot at %.0f", rate);
            block(r);
            CHECK(quiet(r), "disarmed, bypassed, nothing pending at %.0f", rate);

            N60AncLaneFeedArm(r.feed);
            CHECK(!quiet(r), "armed at %.0f", rate);
            N60AncLaneFeedDisarm(r.feed);
            CHECK(quiet(r), "disarmed again, the gain never left zero at %.0f", rate);

            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            CHECK(!quiet(r), "a live lease, before any block at %.0f", rate);
            block(r);
            CHECK(!quiet(r), "a live lease at %.0f", rate);
            N60AncLaneFeedReleaseLease(r.feed);
            block(r);
            CHECK(quiet(r), "lease released at %.0f", rate);

            const N60AncLaneFeedTap taps[] = {N60AncLaneFeedTapAmbient, N60AncLaneFeedTapQuietZone,
                                              N60AncLaneFeedTapSpeakerDrive};
            for (N60AncLaneFeedTap tap : taps) {
                N60AncLaneFeedSetTapDemand(r.feed, tap, true);
                CHECK(!quiet(r), "tap %d demanded at %.0f", static_cast<int>(tap), rate);
                N60AncLaneFeedSetTapDemand(r.feed, tap, false);
                CHECK(quiet(r), "tap %d released at %.0f", static_cast<int>(tap), rate);
            }

            CHECK(N60AncLaneFeedSetInnerProcessor(r.feed, innerScaleHalf, nullptr), "inner at %.0f", rate);
            CHECK(!quiet(r), "a hosted rack at %.0f", rate);
            N60AncLaneFeedSetInnerProcessor(r.feed, nullptr, nullptr);
            CHECK(quiet(r), "rack removed at %.0f", rate);
            N60AncLaneFeedDestroy(r.feed);
        }
        {
            Rig r;  // the fade: disarmed is not enough until the gain is exactly zero
            CHECK(rigInit(r, rate, true, false, 0.02), "rig at %.0f", rate);
            N60AncLaneFeedArm(r.feed);
            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            runFrames(r, fade);
            CHECK(sourcePeak(r) > 0.0, "playing at %.0f", rate);
            N60ActiveQuietZoneSnapshot off = N60ActiveQuietZoneSnapshotMakeBypassed();
            N60AncLaneFeedSetTonalSnapshot(r.feed, &off);
            N60AncLaneFeedDisarm(r.feed);
            N60AncLaneFeedReleaseLease(r.feed);
            CHECK(!quiet(r), "disarmed with the fade still up at %.0f", rate);
            runFrames(r, fade);
            CHECK(quiet(r), "faded out at %.0f", rate);
            N60AncLaneFeedDestroy(r.feed);
        }
        {
            Rig r;  // an expired lease holds it until a block has seen it end
            CHECK(rigInit(r, rate, false, false, 0.02), "rig at %.0f", rate);
            N60AncLaneFeedRenewLease(r.feed, 1);
            CHECK(!quiet(r), "a one-frame lease at %.0f", rate);
            block(r);
            block(r);
            CHECK(quiet(r), "the expired lease was seen at %.0f", rate);
            N60AncLaneFeedDestroy(r.feed);
        }
        {
            Rig r;  // feed-forward: armed, or reference not yet consumed
            CHECK(rigInit(r, rate, false, true, 0.02), "rig at %.0f", rate);
            float w[8] = {-0.5f, 0, 0, 0, 0, 0, 0, 0}, z[8] = {};
            CHECK(N60AncLaneFeedSetFeedForwardWeights(r.feed, w, z, 1u), "weights at %.0f", rate);
            block(r);
            CHECK(quiet(r), "attached but not armed at %.0f", rate);
            float chunk[kBlock] = {};
            N60AncLaneFeedPushReference(r.feed, N60AncLaneFeedReferenceOutputIndex(r.feed), chunk, kBlock);
            CHECK(!quiet(r), "reference waiting at %.0f", rate);
            runFrames(r, 2u * kBlock);
            CHECK(quiet(r), "reference consumed at %.0f", rate);
            N60AncLaneFeedPushReference(r.feed, N60AncLaneFeedReferenceOutputIndex(r.feed), chunk, kBlock);
            CHECK(N60AncLaneFeedFeedForwardArm(r.feed, 0.010, 0.005) == N60FeedForwardLiveArmOK, "ff arm at %.0f", rate);
            CHECK(!quiet(r), "feed-forward arm requested at %.0f", rate);
            block(r);
            CHECK(!quiet(r), "feed-forward armed at %.0f", rate);
            N60AncLaneFeedFeedForwardDisarm(r.feed);
            for (int i = 0; i < 4; ++i) block(r);
            runFrames(r, fade);
            CHECK(quiet(r), "feed-forward disarmed and faded at %.0f", rate);
            N60AncLaneFeedDestroy(r.feed);
        }
    }
}

int main() {
    directStereoTests();
    quiescenceTests();
    for (double rate : kRates) {
        const uint64_t leaseLong = static_cast<uint64_t>(rate * 600.0);

        // Config validation.
        {
            N60AncLaneFeedConfig bad = {};
            CHECK(!N60AncLaneFeedConfigIsValid(&bad), "empty config accepted");
            CHECK(!N60AncLaneFeedConfigIsValid(nullptr), "null config accepted");
        }

        // 2. Zero until armed, with a lease, and when the lease is gone.
        {
            Rig r;
            CHECK(rigInit(r, rate, true, false, 0.05), "rig at %.0f", rate);
            for (int i = 0; i < 40; ++i) { block(r); CHECK(sourcesExactlyZero(r), "output while disarmed at %.0f", rate); }
            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            for (int i = 0; i < 10; ++i) { block(r); CHECK(sourcesExactlyZero(r), "output with lease but disarmed at %.0f", rate); }
            N60AncLaneFeedReleaseLease(r.feed);
            N60AncLaneFeedArm(r.feed);
            for (int i = 0; i < 10; ++i) { block(r); CHECK(sourcesExactlyZero(r), "output armed without lease at %.0f", rate); }
            N60AncLaneFeedRenewLease(r.feed, 1);  // expires after one frame
            runFrames(r, 4 * kBlock);
            CHECK(sourcesExactlyZero(r), "output with an expired lease at %.0f", rate);
            N60AncLaneFeedDestroy(r.feed);
        }

        // 1. Lanes equal the offline render through the shared splitter.
        {
            Rig r;
            CHECK(rigInit(r, rate, true, false, 0.05), "rig at %.0f", rate);
            N60ActiveQuietZoneRuntime ref;
            N60ActiveQuietZoneRuntimeReset(&ref, rate);
            CHECK(N60ActiveQuietZoneRuntimeSchedule(&ref, &r.tonal, rate), "offline schedule at %.0f", rate);
            N60SpeakerBusSplitterRuntime split = {};
            split.snapshot = r.splitter;
            N60AncLaneFeedArm(r.feed);
            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            const double upStep = 1.0 / (0.05 * rate);
            double gain = 0.0;
            double maxErr = 0.0, peak = 0.0;
            const uint64_t total = static_cast<uint64_t>(rate * 0.25);
            for (uint64_t done = 0; done < total; done += kBlock) {
                block(r);
                for (uint32_t i = 0; i < kBlock; ++i) {
                    N60ActiveQuietZoneRuntimeAccumulateProgramme(&ref, 0.0f, 0.0f);
                    float tl = 0.0f, tr = 0.0f;
                    N60ActiveQuietZoneRuntimeProcessFrame(&ref, &tl, &tr);
                    gain = std::fmin(1.0, gain + upStep);
                    const float g = static_cast<float>(gain);
                    const float cl = std::fmax(-1.0f, std::fmin(1.0f, tl * g));
                    const float cr = std::fmax(-1.0f, std::fmin(1.0f, tr * g));
                    float b[N60_SPLITTER_BUS_COUNT];
                    N60SpeakerBusSplitterProcess(&split, cl, cr, b);
                    const float eL = b[N60_SPLITTER_BUS_LEFT_LOW] + b[N60_SPLITTER_BUS_LEFT_MID] + b[N60_SPLITTER_BUS_LEFT_HIGH];
                    const float eR = b[N60_SPLITTER_BUS_RIGHT_LOW] + b[N60_SPLITTER_BUS_RIGHT_MID] + b[N60_SPLITTER_BUS_RIGHT_HIGH];
                    const float eS = b[N60_SPLITTER_BUS_SUB_MONO];
                    maxErr = std::fmax(maxErr, std::fabs(eL - r.lanes[2][i]));
                    maxErr = std::fmax(maxErr, std::fabs(eR - r.lanes[3][i]));
                    maxErr = std::fmax(maxErr, std::fabs(eS - r.lanes[4][i]));
                }
                peak = std::fmax(peak, sourcePeak(r));
            }
            CHECK(peak > 0.001, "lanes silent with a tone at %.0f (peak %g)", rate, peak);
            CHECK(maxErr < 1e-6, "lanes differ from the offline render by %g at %.0f", maxErr, rate);
            const N60AncLaneFeedStatus st = N60AncLaneFeedGetStatus(r.feed);
            CHECK(st.armed && st.leaseActive && st.gain > 0.99f, "status armed %d lease %d gain %g at %.0f",
                  st.armed, st.leaseActive, st.gain, rate);
            CHECK(st.renderedFrames == ((total + kBlock - 1) / kBlock) * kBlock, "rendered frames at %.0f", rate);
            N60AncLaneFeedDestroy(r.feed);
        }

        // 3. Lease expiry and Disarm silence the lanes within 20 ms (plus one block).
        for (int mode = 0; mode < 2; ++mode) {
            Rig r;
            CHECK(rigInit(r, rate, true, false, 0.05), "rig at %.0f", rate);
            N60AncLaneFeedArm(r.feed);
            const uint64_t leaseFrames = static_cast<uint64_t>(rate * 0.3);
            N60AncLaneFeedRenewLease(r.feed, mode == 0 ? leaseFrames : leaseLong);
            runFrames(r, static_cast<uint64_t>(rate * 0.2));
            CHECK(sourcePeak(r) > 0.001, "not playing before the cut at %.0f", rate);
            uint64_t cutAt = 0;
            if (mode == 1) {
                N60AncLaneFeedDisarm(r.feed);
                cutAt = N60AncLaneFeedGetStatus(r.feed).renderedFrames;
            } else {
                cutAt = leaseFrames;
            }
            const uint64_t silentBy = cutAt + static_cast<uint64_t>(rate * 0.020) + 2u * kBlock;
            while (N60AncLaneFeedGetStatus(r.feed).renderedFrames < silentBy) block(r);
            block(r);
            CHECK(sourcesExactlyZero(r), "mode %d not silent within 20 ms at %.0f (peak %g)", mode, rate, sourcePeak(r));
            if (mode == 0) {
                CHECK(N60AncLaneFeedGetStatus(r.feed).leaseExpiries == 1, "lease expiry count at %.0f", rate);
            }
            N60AncLaneFeedDestroy(r.feed);
        }

        // 5. Reset clears the arm, the lease and the history, and keeps the snapshot.
        {
            Rig r;
            CHECK(rigInit(r, rate, true, false, 0.05), "rig at %.0f", rate);
            N60AncLaneFeedArm(r.feed);
            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            runFrames(r, static_cast<uint64_t>(rate * 0.2));
            N60AncLaneFeedReset(r.feed);
            const N60AncLaneFeedStatus st = N60AncLaneFeedGetStatus(r.feed);
            CHECK(!st.armed && !st.leaseActive && st.gain == 0.0f && st.renderedFrames == 0,
                  "reset left state at %.0f", rate);
            runFrames(r, 4 * kBlock);
            CHECK(sourcesExactlyZero(r), "output after reset at %.0f", rate);
            N60AncLaneFeedArm(r.feed);
            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            runFrames(r, static_cast<uint64_t>(rate * 0.2));
            CHECK(sourcePeak(r) > 0.001, "snapshot lost across reset at %.0f", rate);
            N60AncLaneFeedDestroy(r.feed);
        }

        // 5b. Non-finite programme samples are zeroed and counted.
        {
            Rig r;
            CHECK(rigInit(r, rate, true, false, 0.05), "rig at %.0f", rate);
            r.inLanes[0][3] = std::numeric_limits<float>::quiet_NaN();
            r.inLanes[1][7] = std::numeric_limits<float>::infinity();
            N60AncLaneFeedArm(r.feed);
            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            block(r);
            CHECK(N60AncLaneFeedGetStatus(r.feed).nonFiniteSamples == 2u, "non-finite count %llu at %.0f",
                  static_cast<unsigned long long>(N60AncLaneFeedGetStatus(r.feed).nonFiniteSamples), rate);
            for (uint32_t ch = 2; ch <= 4; ++ch) for (float x : r.lanes[ch]) CHECK(std::isfinite(x), "non-finite output at %.0f", rate);
            N60AncLaneFeedDestroy(r.feed);
        }

        // 6. Pass-through and refusal.
        {
            Rig r;
            CHECK(rigInit(r, rate, true, false, 0.05), "rig at %.0f", rate);
            for (uint32_t i = 0; i < kBlock; ++i) {
                r.inLanes[0][i] = 0.1f * static_cast<float>(i % 7);
                r.inLanes[1][i] = -0.05f * static_cast<float>(i % 5);
                r.inLanes[5][i] = 0.3f;
            }
            for (uint32_t ch = 0; ch < kChannels; ++ch) r.lanes[ch] = r.inLanes[ch];
            // Same arrays in and out, as the graph passes them.
            for (uint32_t ch = 0; ch < kChannels; ++ch) r.inPtr[ch] = r.lanes[ch].data();
            N60AncLaneFeedArm(r.feed);
            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            CHECK(block(r) == 1, "process failed at %.0f", rate);
            bool same = true;
            for (uint32_t i = 0; i < kBlock; ++i) {
                same = same && r.lanes[0][i] == r.inLanes[0][i] && r.lanes[1][i] == r.inLanes[1][i]
                    && r.lanes[5][i] == r.inLanes[5][i];
            }
            CHECK(same, "programme or spare lanes changed at %.0f", rate);
            CHECK(N60AncLaneFeedProcess(r.feed, r.inPtr, r.outPtr, kChannels - 1u, kBlock) == 0, "wrong channels accepted");
            CHECK(N60AncLaneFeedGetStatus(r.feed).faults == 1, "fault count at %.0f", rate);
            N60AncLaneFeedDestroy(r.feed);
        }

        // 8. No allocation in the realtime call, including a block longer than the chunk.
        {
            Rig r;
            CHECK(rigInit(r, rate, true, true, 0.05), "rig at %.0f", rate);
            const uint32_t longFrames = 10000;  // 2.4 chunks of 4096
            std::vector<float> big[kChannels];
            const float *bi[kChannels];
            float *bo[kChannels];
            for (uint32_t ch = 0; ch < kChannels; ++ch) { big[ch].assign(longFrames, 0.0f); bi[ch] = bo[ch] = nullptr; }
            for (uint32_t ch = 0; ch < kChannels; ++ch) { bi[ch] = big[ch].data(); bo[ch] = big[ch].data(); }
            N60AncLaneFeedArm(r.feed);
            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            allocs.store(0);
            armedCount.store(true);
            for (int i = 0; i < 20; ++i) N60AncLaneFeedProcess(r.feed, bi, bo, kChannels, longFrames);
            for (int i = 0; i < 20; ++i) block(r);
            armedCount.store(false);
            CHECK(allocs.load() == 0, "%ld allocations in process at %.0f", allocs.load(), rate);
            CHECK(N60AncLaneFeedGetStatus(r.feed).renderedFrames == 20u * longFrames + 20u * kBlock, "long block frames at %.0f", rate);
            N60AncLaneFeedDestroy(r.feed);
        }

        // 7. Live feed-forward: plays only while armed with a lease; the reference ring advances with the output.
        {
            Rig r;
            CHECK(rigInit(r, rate, false, true, 0.05), "rig at %.0f", rate);
            float w[8] = {-0.5f, 0, 0, 0, 0, 0, 0, 0}, z[8] = {};
            CHECK(N60AncLaneFeedSetFeedForwardWeights(r.feed, w, z, 1u), "weights at %.0f", rate);
            uint64_t pushed = 0;
            auto pump = [&]() {
                const uint64_t want = N60AncLaneFeedReferenceOutputIndex(r.feed) + 4u * kBlock;
                while (pushed < want) {
                    float chunk[kBlock];
                    for (uint32_t i = 0; i < kBlock; ++i) {
                        chunk[i] = 0.5f * std::sin(static_cast<float>(2.0 * M_PI * 60.0 * static_cast<double>(pushed + i) / rate));
                    }
                    pushed = N60AncLaneFeedPushReference(r.feed, pushed, chunk, kBlock);
                }
            };
            // Not armed: the filter may arm, but nothing plays.
            CHECK(N60AncLaneFeedFeedForwardArm(r.feed, 0.010, 0.005) == N60FeedForwardLiveArmOK, "ff arm at %.0f", rate);
            double quiet = 0.0;
            for (int i = 0; i < 40; ++i) { pump(); block(r); quiet = std::fmax(quiet, sourcePeak(r)); }
            CHECK(quiet == 0.0, "ff played while the feed was disarmed at %.0f", rate);
            N60AncLaneFeedArm(r.feed);
            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            double loud = 0.0;
            for (uint64_t done = 0; done < static_cast<uint64_t>(rate * 0.4); done += kBlock) { pump(); block(r); loud = std::fmax(loud, sourcePeak(r)); }
            CHECK(loud > 0.02, "ff silent while armed at %.0f (peak %g)", rate, loud);
            CHECK(N60AncLaneFeedReferenceOutputIndex(r.feed) == N60AncLaneFeedGetStatus(r.feed).renderedFrames,
                  "reference index %llu vs rendered %llu at %.0f",
                  static_cast<unsigned long long>(N60AncLaneFeedReferenceOutputIndex(r.feed)),
                  static_cast<unsigned long long>(N60AncLaneFeedGetStatus(r.feed).renderedFrames), rate);
            {
                const uint64_t idx = N60AncLaneFeedReferenceOutputIndex(r.feed);
                const uint32_t ahead = N60AncLaneFeedReferenceAheadFrames(r.feed);
                CHECK(ahead == static_cast<uint32_t>(pushed > idx ? pushed - idx : 0u),
                      "reference ahead %u vs pushed-index %llu at %.0f", ahead,
                      static_cast<unsigned long long>(pushed - idx), rate);
                (void)N60AncLaneFeedFeedForwardEchoStatus(r.feed);
            }
            N60AncLaneFeedReleaseLease(r.feed);
            runFrames(r, static_cast<uint64_t>(rate * 0.1));
            for (int i = 0; i < 3; ++i) { pump(); block(r); }
            CHECK(sourcesExactlyZero(r), "ff played after the lease was released at %.0f", rate);
            // A push far beyond the ring is trimmed, not wrapped over unread frames; the output index is unchanged.
            {
                const uint64_t before = N60AncLaneFeedReferenceOutputIndex(r.feed);
                std::vector<float> big(2u * N60AncLaneFeedReferenceRingFrames, 0.25f);
                const uint64_t next = N60AncLaneFeedPushReference(r.feed, before, big.data(),
                                                                  static_cast<uint32_t>(big.size()));
                CHECK(next == before + big.size(), "oversized push returned %llu at %.0f", static_cast<unsigned long long>(next), rate);
                CHECK(N60AncLaneFeedReferenceOutputIndex(r.feed) == before, "push moved the output index at %.0f", rate);
            }
            // G15: an unconsumed zero-filled gap is widened by the next gap, never narrowed (the echo stage then skips
            // at least as much). Reset first so the timeline is at 0 and nothing is consumed.
            N60AncLaneFeedReset(r.feed);
            {
                float chunk[16] = {};
                uint64_t from = 0, to = 0;
                CHECK(!N60AncLaneFeedReferenceZeroSpan(r.feed, &from, &to), "span before any gap at %.0f", rate);
                N60AncLaneFeedPushReference(r.feed, 0, chunk, 16);
                CHECK(!N60AncLaneFeedReferenceZeroSpan(r.feed, &from, &to), "contiguous push made a span at %.0f", rate);
                N60AncLaneFeedPushReference(r.feed, 16 + 100, chunk, 16);   // gap [16, 116)
                CHECK(N60AncLaneFeedReferenceZeroSpan(r.feed, &from, &to) && from == 16 && to == 116,
                      "first gap [%llu, %llu) at %.0f", static_cast<unsigned long long>(from), static_cast<unsigned long long>(to), rate);
                N60AncLaneFeedPushReference(r.feed, 132 + 300, chunk, 16);  // second gap [132, 432), first unconsumed
                CHECK(N60AncLaneFeedReferenceZeroSpan(r.feed, &from, &to) && from == 16 && to == 432,
                      "merged gap [%llu, %llu) at %.0f", static_cast<unsigned long long>(from), static_cast<unsigned long long>(to), rate);
            }
            // Reset restarts the reference timeline at 0; a push from 0 then plays again once armed.
            N60AncLaneFeedReset(r.feed);
            CHECK(N60AncLaneFeedReferenceOutputIndex(r.feed) == 0u, "reference index after reset %llu at %.0f",
                  static_cast<unsigned long long>(N60AncLaneFeedReferenceOutputIndex(r.feed)), rate);
            CHECK(N60AncLaneFeedFeedForwardArm(r.feed, 0.010, 0.005) == N60FeedForwardLiveArmOK, "ff re-arm after reset at %.0f", rate);
            pushed = 0;
            N60AncLaneFeedArm(r.feed);
            N60AncLaneFeedRenewLease(r.feed, leaseLong);
            double again = 0.0;
            for (uint64_t done = 0; done < static_cast<uint64_t>(rate * 0.4); done += kBlock) { pump(); block(r); again = std::fmax(again, sourcePeak(r)); }
            CHECK(again > 0.02, "ff silent after reset and re-push at %.0f (peak %g)", rate, again);
            N60AncLaneFeedDestroy(r.feed);
        }
    }

    // 4. The default fade-in is a 3 s linear ramp (checked once at 48 kHz; the step is rate-scaled by construction).
    {
        Rig r;
        CHECK(rigInit(r, 48000.0, true, false, 0.0), "rig for fade-in");
        N60AncLaneFeedArm(r.feed);
        N60AncLaneFeedRenewLease(r.feed, 48000ull * 600ull);
        runFrames(r, static_cast<uint64_t>(48000.0 * 1.5));
        const float half = N60AncLaneFeedGetStatus(r.feed).gain;
        CHECK(std::fabs(half - 0.5f) < 0.01f, "gain at 1.5 s is %g", half);
        runFrames(r, static_cast<uint64_t>(48000.0 * 1.5) + 2u * kBlock);
        CHECK(N60AncLaneFeedGetStatus(r.feed).gain >= 0.999f, "gain at 3 s is %g", N60AncLaneFeedGetStatus(r.feed).gain);
        N60AncLaneFeedDestroy(r.feed);
    }

    // 9. Reference taps (E26 S7b2c, G26): off by default; the ambient and drive taps carry programme (at the programme
    //    scale) plus anti-noise, the quiet-zone tap the anti-noise alone; the drive tap is anchored per chunk and all or
    //    nothing; Reset clears the frames and keeps the demand.
    for (double rate : kRates) {
        Rig r;
        CHECK(rigInit(r, rate, true, false, 0.05), "tap rig at %.0f", rate);
        for (uint32_t i = 0; i < kBlock; ++i) { r.inLanes[0][i] = 0.3f; r.inLanes[1][i] = -0.2f; }
        block(r);
        CHECK(N60AncLaneFeedTapGetSnapshot(r.feed, N60AncLaneFeedTapAmbient).capturedFrames == 0, "tap recorded without demand at %.0f", rate);
        N60AncLaneFeedSetTapDemand(r.feed, N60AncLaneFeedTapAmbient, true);
        N60AncLaneFeedSetTapDemand(r.feed, N60AncLaneFeedTapQuietZone, true);
        N60AncLaneFeedSetTapDemand(r.feed, N60AncLaneFeedTapSpeakerDrive, true);
        N60AncLaneFeedSetProgrammeScale(r.feed, 0.5f);
        N60AncLaneFeedSetHostTime(r.feed, 1000);
        block(r);
        N60AncLaneFeedSetHostTime(r.feed, 2000);
        block(r);
        std::vector<N60AncLaneFeedFramePair> amb(4 * kBlock), qz(4 * kBlock), drv(4 * kBlock);
        const uint32_t na = N60AncLaneFeedTapRead(r.feed, N60AncLaneFeedTapAmbient, amb.data(), 4 * kBlock);
        const uint32_t nq = N60AncLaneFeedTapRead(r.feed, N60AncLaneFeedTapQuietZone, qz.data(), 4 * kBlock);
        const uint32_t nd = N60AncLaneFeedTapRead(r.feed, N60AncLaneFeedTapSpeakerDrive, drv.data(), 4 * kBlock);
        CHECK(na == 2 * kBlock && nq == 2 * kBlock && nd == 2 * kBlock, "tap counts %u %u %u at %.0f", na, nq, nd, rate);
        double maxErr = 0.0;
        for (uint32_t i = 0; i < nd && i < na && i < nq; ++i) {
            maxErr = std::fmax(maxErr, std::fabs(amb[i].left - drv[i].left));
            maxErr = std::fmax(maxErr, std::fabs(amb[i].left - (0.15f + qz[i].left)));
            maxErr = std::fmax(maxErr, std::fabs(amb[i].right - (-0.10f + qz[i].right)));
        }
        CHECK(maxErr < 1e-6, "tap content error %g at %.0f", maxErr, rate);
        N60AncLaneFeedAnchor anchors[4] = {};
        const uint32_t nanchor = N60AncLaneFeedAnchorsRead(r.feed, anchors, 4);
        CHECK(nanchor == 2 && anchors[0].outputHostTime == 1000 && anchors[1].outputHostTime == 2000
              && anchors[0].firstFrameIndex == 0 && anchors[1].firstFrameIndex == kBlock
              && anchors[0].frames == kBlock && anchors[1].frames == kBlock,
              "anchors %u at %.0f", nanchor, rate);
        // A full drive ring drops whole chunks (and counts the anchor), never part of one.
        const uint32_t chunks = N60AncLaneFeedDriveRingFrames / kBlock + 4;
        for (uint32_t i = 0; i < chunks; ++i) block(r);
        const N60AncLaneFeedTapSnapshot full = N60AncLaneFeedTapGetSnapshot(r.feed, N60AncLaneFeedTapSpeakerDrive);
        CHECK(full.droppedFrames > 0 && full.droppedFrames % kBlock == 0 && full.availableFrames % kBlock == 0,
              "drive ring partial chunk (dropped %llu avail %u) at %.0f", static_cast<unsigned long long>(full.droppedFrames), full.availableFrames, rate);
        N60AncLaneFeedTapDiscard(r.feed, N60AncLaneFeedTapSpeakerDrive);
        CHECK(N60AncLaneFeedTapGetSnapshot(r.feed, N60AncLaneFeedTapSpeakerDrive).availableFrames == 0, "discard at %.0f", rate);
        block(r);
        N60AncLaneFeedReset(r.feed);
        const N60AncLaneFeedTapSnapshot afterReset = N60AncLaneFeedTapGetSnapshot(r.feed, N60AncLaneFeedTapAmbient);
        CHECK(afterReset.availableFrames == 0 && afterReset.enabled, "reset kept frames or lost demand at %.0f", rate);
        N60AncLaneFeedDestroy(r.feed);
    }

    // 10. E23 T2 (ported from the retired kernel harness e4_ff_live_wiring): the live feed-forward gate, reference loss
    //     and the reference ring contract, on the lane feed that ships.
    for (double rate : kRates) {
        const uint64_t leaseLongFrames = static_cast<uint64_t>(rate * 600.0);
        const uint64_t fadeFrames = static_cast<uint64_t>(rate * 0.050);  // the 50 ms arm ramp also fades the trip out
        Rig r;
        CHECK(rigInit(r, rate, false, true, 0.05), "ff gate rig at %.0f", rate);
        float w[8] = {-0.5f, 0, 0, 0, 0, 0, 0, 0}, z[8] = {};
        // Arm is refused with no weights, then on a short lead; nothing plays after a refusal.
        CHECK(N60AncLaneFeedFeedForwardArm(r.feed, 0.010, 0.005) == N60FeedForwardLiveArmNoWeights, "arm without weights at %.0f", rate);
        CHECK(N60AncLaneFeedSetFeedForwardWeights(r.feed, w, z, 1u), "weights (gate) at %.0f", rate);
        CHECK(N60AncLaneFeedFeedForwardArm(r.feed, 0.001, 0.005) == N60FeedForwardLiveArmShortLead, "short lead at %.0f", rate);
        N60AncLaneFeedArm(r.feed);
        N60AncLaneFeedRenewLease(r.feed, leaseLongFrames);
        uint64_t pushed = 0;
        bool feeding = true;
        auto pump = [&]() {
            if (!feeding) return;
            const uint64_t want = N60AncLaneFeedReferenceOutputIndex(r.feed) + 4u * kBlock + kBlock;
            while (pushed < want) {
                float chunk[kBlock];
                for (uint32_t i = 0; i < kBlock; ++i)
                    chunk[i] = 0.5f * std::sin(static_cast<float>(2.0 * M_PI * 60.0 * static_cast<double>(pushed + i) / rate));
                pushed = N60AncLaneFeedPushReference(r.feed, pushed, chunk, kBlock);
            }
        };
        double refused = 0.0;
        for (int i = 0; i < 30; ++i) { pump(); block(r); refused = std::fmax(refused, sourcePeak(r)); }
        CHECK(refused == 0.0, "output after a refused arm at %.0f", rate);
        // Armed and fed: plays, no underruns.
        CHECK(N60AncLaneFeedFeedForwardArm(r.feed, 0.010, 0.005) == N60FeedForwardLiveArmOK, "arm at %.0f", rate);
        double loud = 0.0;
        for (uint64_t done = 0; done < static_cast<uint64_t>(rate * 0.4); done += kBlock) { pump(); block(r); loud = std::fmax(loud, sourcePeak(r)); }
        CHECK(loud > 0.02, "ff silent when armed and fed at %.0f", rate);
        CHECK(N60AncLaneFeedGetStatus(r.feed).referenceUnderruns == 0u, "underruns while fed at %.0f", rate);
        // The reference stops: play out what was pushed, then silence within the 50 ms ramp plus two callbacks, tripped for
        // reference loss, and the filter cannot be re-armed without a reset.
        feeding = false;
        runFrames(r, 5u * kBlock + 2u * kBlock);
        runFrames(r, fadeFrames + 2u * kBlock);
        double after = 0.0;
        for (int i = 0; i < 20; ++i) { block(r); after = std::fmax(after, sourcePeak(r)); }
        CHECK(after < 1e-6, "output not silent (-120 dBFS; only the crossover tail may ring) after reference loss at %.0f (%g)", rate, after);
        const N60FeedForwardLiveStatus lost = N60AncLaneFeedFeedForwardStatus(r.feed);
        CHECK(lost.state == N60FeedForwardLiveTripped && lost.tripReason == N60FeedForwardLiveTripReferenceLost,
              "state %u reason %u after loss at %.0f", lost.state, lost.tripReason, rate);
        CHECK(N60AncLaneFeedGetStatus(r.feed).referenceUnderruns >= 2u, "underruns after loss at %.0f", rate);
        CHECK(N60AncLaneFeedFeedForwardArm(r.feed, 0.010, 0.005) == N60FeedForwardLiveArmTripped, "tripped filter re-armed at %.0f", rate);
        N60AncLaneFeedDestroy(r.feed);

        // The reference ring: a late push is dropped (returns the output index), a gap push returns the end of the span.
        Rig c;
        CHECK(rigInit(c, rate, false, true, 0.05), "ring rig at %.0f", rate);
        for (int i = 0; i < 4; ++i) block(c);
        float ones[kBlock];
        for (uint32_t i = 0; i < kBlock; ++i) ones[i] = 1.0f;
        const uint64_t idx = N60AncLaneFeedReferenceOutputIndex(c.feed);
        CHECK(idx == 4u * kBlock, "output index %llu at %.0f", static_cast<unsigned long long>(idx), rate);
        CHECK(N60AncLaneFeedPushReference(c.feed, idx - kBlock, ones, kBlock) == idx, "late push return at %.0f", rate);
        CHECK(N60AncLaneFeedPushReference(c.feed, idx + kBlock, ones, kBlock) == idx + 2u * kBlock, "gap push return at %.0f", rate);
        N60AncLaneFeedDestroy(c.feed);
    }

    if (failures == 0) std::printf("e26_anc_lane_feed: all checks passed\n");
    return failures == 0 ? 0 : 1;
}
