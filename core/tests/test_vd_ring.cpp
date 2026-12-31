// E36 S3: behavioural tests for the virtual driver programme ring and clock steering (n60/vd_ring.h) at the eight
// standard rates. Deterministic: seeded generator, no wall clock.
#include "n60/vd_ring.h"
#include "n60/vd_forward.h"

#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <utility>
#include <vector>

static int failures = 0;
#define CHECK(cond, msg)                                                  \
    do {                                                                  \
        if (!(cond)) {                                                    \
            std::fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, msg); \
            ++failures;                                                   \
        }                                                                 \
    } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const uint32_t kChannels[] = {2, 6, 8, 12, 16};  // stereo, 5.1, 7.1, 7.1.4, the build constant

struct Lcg {
    uint32_t s;
    uint32_t next() { s = s * 1664525u + 1013904223u; return s >> 8; }
    double unit() { return (next() & 0xFFFF) / 65536.0; }
};

// Sample value is a pure function of (frame, channel) so any gap or reorder shows.
static float sampleAt(uint64_t frame, uint32_t ch) { return static_cast<float>(frame % 100003u) + 0.001f * static_cast<float>(ch); }

static std::vector<unsigned char> makeRing(uint32_t channels, uint32_t rate) {
    std::vector<unsigned char> mem(N60_VD_RING_BYTES, 0);
    CHECK(n60_vd_ring_writer_init(mem.data(), mem.size(), channels, rate) == N60_VD_OK, "writer init");
    return mem;
}

static void writeFrames(std::vector<unsigned char> &mem, uint32_t channels, uint64_t first, uint32_t count) {
    std::vector<float> block(static_cast<size_t>(count) * channels);
    for (uint32_t i = 0; i < count; ++i)
        for (uint32_t c = 0; c < channels; ++c) block[static_cast<size_t>(i) * channels + c] = sampleAt(first + i, c);
    n60_vd_ring_write(mem.data(), block.data(), count, 1);
}

static void testGeometry() {
    CHECK(n60_vd_ring_abi_version() == N60_VD_RING_ABI_VERSION, "abi version");
    CHECK(n60_vd_ring_capacity_frames(0) == 0 && n60_vd_ring_capacity_frames(17) == 0, "invalid channels");
    // 384 kHz with 12 channels fits the fixed ring with at least 0.4 s of room; so does 16 channels with 0.3 s.
    CHECK(n60_vd_ring_capacity_frames(12) >= 0.4 * 384000.0, "12 channels at 384 kHz fit");
    CHECK(n60_vd_ring_capacity_frames(16) >= 0.3 * 384000.0, "16 channels at 384 kHz fit");
    CHECK(sizeof(n60_vd_ring_header) <= N60_VD_RING_HEADER_BYTES, "header fits");
    std::vector<unsigned char> mem(N60_VD_RING_BYTES, 0);
    n60_vd_ring_reader r;
    CHECK(n60_vd_ring_reader_attach(&r, mem.data(), mem.size(), 0) == N60_VD_ERR_MAGIC, "blank memory refused");
    CHECK(n60_vd_ring_reader_attach(&r, mem.data(), 100, 0) == N60_VD_ERR_ARGUMENT, "short mapping refused");
    CHECK(n60_vd_ring_writer_init(mem.data(), mem.size(), 17, 48000) == N60_VD_ERR_GEOMETRY, "17 channels refused");
    n60_vd_ring_writer_init(mem.data(), mem.size(), 2, 48000);
    reinterpret_cast<n60_vd_ring_header *>(mem.data())->layoutVersion = 99;
    CHECK(n60_vd_ring_reader_attach(&r, mem.data(), mem.size(), 0) == N60_VD_ERR_VERSION, "unknown layout version refused");
}

// Writes `count` frames in blocks of `chunk`, so the writer's reported block size is `chunk`.
static void writeChunked(std::vector<unsigned char> &mem, uint32_t channels, uint64_t first, uint32_t count, uint32_t chunk) {
    for (uint32_t done = 0; done < count; done += chunk)
        writeFrames(mem, channels, first + done, count - done < chunk ? count - done : chunk);
}

// Steady state: writer and reader at the same clock, jittered block sizes; every sample arrives in order, bit exact.
static void testStreaming(double rate, uint32_t channels) {
    auto mem = makeRing(channels, static_cast<uint32_t>(rate));
    n60_vd_ring_reader reader;
    CHECK(n60_vd_ring_reader_attach(&reader, mem.data(), mem.size(), 1024) == N60_VD_OK, "attach");
    Lcg rng{static_cast<uint32_t>(rate) ^ channels};
    uint64_t written = 0, expected = 0;
    bool started = false;
    const uint32_t outCh = 2;  // the stereo bridge: first two programme channels
    std::vector<float> out(2048 * outCh);
    uint64_t mismatches = 0, real = 0;
    const uint64_t total = static_cast<uint64_t>(rate * 2.0);
    while (written < total) {
        const uint32_t block = 128 + (rng.next() % 384);  // reader callback size
        // The writer is a little ahead, in bursts different from the reader's.
        const uint32_t burst = block + (rng.next() % 5) - 2;
        writeFrames(mem, channels, written, burst);
        written += burst;
        const uint32_t got = n60_vd_ring_read(&reader, out.data(), block, outCh);
        if (got > 0 && !started) { started = true; expected = reader.readPos - got; }
        for (uint32_t i = 0; i < got; ++i) {
            for (uint32_t c = 0; c < outCh; ++c)
                if (out[i * outCh + c] != sampleAt(expected + i, c)) ++mismatches;
        }
        if (got < block) {
            for (uint32_t i = got; i < block; ++i)
                for (uint32_t c = 0; c < outCh; ++c) if (out[i * outCh + c] != 0.0f) ++mismatches;
        }
        expected += got;
        real += got;
    }
    CHECK(started && real > total / 2, "audio flowed");
    CHECK(mismatches == 0, "bit exact, in order");
    CHECK(reader.droppedFrames == 0 && reader.overruns == 0, "no drops at matched clocks");
}

static void testChannelMapping() {
    auto mem = makeRing(6, 48000);
    n60_vd_ring_reader reader;
    n60_vd_ring_reader_attach(&reader, mem.data(), mem.size(), 64);
    writeChunked(mem, 6, 0, 256, 16);
    std::vector<float> out(64 * 8);
    uint32_t got = n60_vd_ring_read(&reader, out.data(), 64, 8);  // wider than the ring: extras are zero
    CHECK(got == 64, "full block");
    bool ok = true;
    for (uint32_t i = 0; i < got; ++i) {
        for (uint32_t c = 0; c < 6; ++c) ok = ok && out[i * 8 + c] == sampleAt(reader.readPos - got + i, c);
        ok = ok && out[i * 8 + 6] == 0.0f && out[i * 8 + 7] == 0.0f;
    }
    CHECK(ok, "extra output channels are silent");
}

// A callback larger than the default prime level works when the prime level is two callbacks (what the app passes).
static void testLargeCallbacks() {
    for (double rate : kRates) {
        auto mem = makeRing(12, static_cast<uint32_t>(rate));
        n60_vd_ring_reader reader;
        CHECK(n60_vd_ring_reader_attach(&reader, mem.data(), mem.size(), 2 * 2048) == N60_VD_OK, "attach");
        std::vector<float> out(2048 * 2);
        uint64_t written = 0;
        writeFrames(mem, 12, 0, 4096);
        written = 4096;
        for (int i = 0; i < 200; ++i) {
            writeFrames(mem, 12, written, 2048);
            written += 2048;
            n60_vd_ring_read(&reader, out.data(), 2048, 2);
        }
        CHECK(reader.underrunFrames == 0 && reader.droppedFrames == 0, "2048-frame callbacks stream cleanly");
    }
}

static void testUnderrunAndPrime() {
    auto mem = makeRing(2, 48000);
    n60_vd_ring_reader reader;
    n60_vd_ring_reader_attach(&reader, mem.data(), mem.size(), 1024);
    std::vector<float> out(600 * 2, 1.0f);
    CHECK(n60_vd_ring_read(&reader, out.data(), 128, 2) == 0 && out[0] == 0.0f, "silence before data");
    CHECK(reader.underrunFrames == 0, "start-up silence is not an underrun");
    writeChunked(mem, 2, 0, 1088, 64);
    CHECK(n60_vd_ring_read(&reader, out.data(), 128, 2) == 0, "below prime plus one read stays silent");
    writeChunked(mem, 2, 1088, 64, 64);
    CHECK(n60_vd_ring_read(&reader, out.data(), 128, 2) == 128, "primed: audio flows");
    CHECK(reader.fillFrames == 1024, "the fill after the first read is the prime level, the steering target");
    CHECK(n60_vd_ring_read(&reader, out.data(), 512, 2) == 512, "512 of the 1024");
    // Drain: 512 left, ask for 600.
    const uint32_t got = n60_vd_ring_read(&reader, out.data(), 600, 2);
    CHECK(got == 512, "partial block when the ring runs dry");
    CHECK(reader.underrunFrames == 600 - 512, "underrun counted");
    CHECK(out[got * 2] == 0.0f && out[599 * 2] == 0.0f, "rest is silence");
    // Re-primes before playing again.
    writeChunked(mem, 2, 1152, 128, 64);
    CHECK(n60_vd_ring_read(&reader, out.data(), 64, 2) == 0, "re-prime after an underrun");
    CHECK(n60_vd_ring_reader_prime_frames(&reader) == 1024, "small blocks leave the base prime alone");
}

static void testDropAndEpoch() {
    auto mem = makeRing(2, 48000);
    n60_vd_ring_reader reader;
    n60_vd_ring_reader_attach(&reader, mem.data(), mem.size(), 512);
    std::vector<float> out(256 * 2);
    uint64_t written = 0;
    const uint32_t cap = n60_vd_ring_capacity_frames(2);
    while (written < cap * 3 / 4) { writeFrames(mem, 2, written, 256); written += 256; }
    const uint32_t got = n60_vd_ring_read(&reader, out.data(), 256, 2);
    CHECK(got == 256 && reader.droppedFrames > 0, "a ring that ran too full drops to the prime level");
    CHECK(out[0] == sampleAt(written - 768, 0), "after the drop, the newest prime level and one read are kept");
    CHECK(reader.fillFrames == 512, "fill reported");
    // Writer restart: epoch changes, reader re-primes at the new position.
    n60_vd_ring_writer_init(mem.data(), mem.size(), 2, 48000);
    CHECK(n60_vd_ring_read(&reader, out.data(), 256, 2) == 0 && reader.epochChanges == 1, "epoch change re-primes");
    writeChunked(mem, 2, 0, 1024, 256);
    CHECK(n60_vd_ring_read(&reader, out.data(), 256, 2) == 256 && out[0] == sampleAt(0, 0), "plays the new stream from its start");
    // Restart with a different channel count: the reader re-reads the geometry and plays aligned audio.
    n60_vd_ring_writer_init(mem.data(), mem.size(), 6, 48000);
    CHECK(n60_vd_ring_read(&reader, out.data(), 256, 2) == 0, "re-primes after a geometry change");
    writeChunked(mem, 6, 0, 1024, 256);
    CHECK(n60_vd_ring_read(&reader, out.data(), 256, 2) == 256 && out[0] == sampleAt(0, 0) && out[1] == sampleAt(0, 1) &&
              out[2] == sampleAt(1, 0), "aligned after a channel-count change");
    // Invalid header: write refuses instead of dividing by zero.
    std::vector<unsigned char> blank(N60_VD_RING_BYTES, 0);
    float one[2] = {0, 0};
    CHECK(n60_vd_ring_write(blank.data(), one, 1, 0) == 0, "write on an unwritten ring does nothing");
}

// E36 S9 (G41): large writer blocks raise the prime level to one read plus one block, only upwards, until a restart.
static void testPrimeFollowsWriteBlock() {
    auto mem = makeRing(2, 48000);
    n60_vd_ring_reader reader;
    n60_vd_ring_reader_attach(&reader, mem.data(), mem.size(), 1024);
    std::vector<float> out(512 * 2);
    writeFrames(mem, 2, 0, 4096);
    CHECK(n60_vd_ring_read(&reader, out.data(), 512, 2) == 0, "one 4096 block is not yet prime plus a read");
    CHECK(n60_vd_ring_reader_prime_frames(&reader) == 4608, "read + block");
    writeFrames(mem, 2, 4096, 4096);
    CHECK(n60_vd_ring_read(&reader, out.data(), 512, 2) == 512, "plays");
    writeFrames(mem, 2, 8192, 256);
    n60_vd_ring_read(&reader, out.data(), 512, 2);
    CHECK(n60_vd_ring_reader_prime_frames(&reader) == 4608, "never lowered while the writer runs");
    reinterpret_cast<n60_vd_ring_header *>(mem.data())->writeBlockFrames = 0xFFFFFFFFu;  // hostile value
    n60_vd_ring_read(&reader, out.data(), 512, 2);
    CHECK(n60_vd_ring_reader_prime_frames(&reader) == 512 + N60_VD_RING_MAX_WRITE_BLOCK, "a block size is bounded");
    n60_vd_ring_writer_init(mem.data(), mem.size(), 2, 48000);
    n60_vd_ring_read(&reader, out.data(), 512, 2);
    CHECK(n60_vd_ring_reader_prime_frames(&reader) == 1024, "a restart returns to the base");
    // A driver before S9 never reports a block: the base holds.
    writeFrames(mem, 2, 0, 4096);
    reinterpret_cast<n60_vd_ring_header *>(mem.data())->writeBlockFrames = 0;
    n60_vd_ring_read(&reader, out.data(), 512, 2);
    CHECK(n60_vd_ring_reader_prime_frames(&reader) == 1024, "unknown block size");
}

// E36 S9 (G41): the whole loop. The writer delivers blocks on its own (offset) clock; the steered scalar takes effect at the
// next 12288-frame period boundary at least 5 ms ahead, as the driver applies it. No underrun or drop after the start.
// The scalar itself is not asserted: with whole blocks the after-read fill beats slowly and the steering follows it (G52).
static void testLargeBlockLoop() {
    constexpr double kPeriod = 12288.0;
    std::vector<float> block(6144 * 2, 0.25f), out(4096 * 2);
    for (double rate : kRates) {
        for (uint32_t w : {384u, 512u, 4096u, 6144u}) {
            for (uint32_t d : {128u, 512u, 4096u}) {
                for (double ppm : {-200.0, 200.0}) {
                    auto mem = makeRing(2, static_cast<uint32_t>(rate));
                    n60_vd_ring_reader reader;
                    const uint32_t base = d * 2 > 1024 ? d * 2 : 1024;
                    n60_vd_ring_reader_attach(&reader, mem.data(), mem.size(), base);
                    n60_vd_steer s;
                    n60_vd_steer_init(&s, rate, base);
                    double applied = 1.0, next = 1.0, switchAt = -1.0, sent = 0.0;
                    double tw = w / (rate * (1.0 + ppm * 1e-6)), tr = 0.37 * d / rate, tc = 0.25;
                    uint64_t ps = 0, pc = 0;
                    const double seconds = 240.0;  // long enough for an uncorrected 200 ppm to use up the margin
                    while (tr < seconds) {
                        if (tw <= tr && tw <= tc) {
                            n60_vd_ring_write(mem.data(), block.data(), w, 1);
                            sent += w;
                            if (switchAt >= 0.0 && sent >= switchAt) { applied = next; switchAt = -1.0; }
                            tw += w / (rate * (1.0 + ppm * 1e-6) * applied);
                        } else if (tc <= tr) {
                            s.targetFrames = n60_vd_ring_reader_prime_frames(&reader);
                            const double mean = n60_vd_ring_reader_mean_fill(&reader, &ps, &pc);
                            if (mean >= 0.0) {
                                next = n60_vd_steer_update(&s, mean, 0.25);
                                if (switchAt < 0.0) switchAt = (std::floor((sent + 0.005 * rate) / kPeriod) + 1.0) * kPeriod;
                            }
                            tc += 0.25;
                        } else {
                            n60_vd_ring_read(&reader, out.data(), d, 2);
                            tr += d / rate;
                        }
                    }
                    const uint32_t expected = d + w > base ? d + w : base;
                    CHECK(n60_vd_ring_reader_prime_frames(&reader) == expected, "prime is max(base, read + block)");
                    CHECK(reader.underrunFrames == 0 && reader.droppedFrames == 0, "large blocks stream without a gap");
                }
            }
        }
    }
}

// Two real threads: nothing torn, nothing out of order (frames may be dropped, never reordered or mixed).
static void testThreads() {
    auto mem = makeRing(2, 48000);
    n60_vd_ring_reader reader;
    n60_vd_ring_reader_attach(&reader, mem.data(), mem.size(), 1024);
    std::atomic<bool> done{false};
    std::atomic<uint64_t> published{0};
    std::thread writer([&] {
        uint64_t n = 0;
        std::vector<float> block(480 * 2);
        for (int burst = 0; burst < 4000; ++burst) {  // a fixed amount of audio, then done: no wall-clock dependence
            for (uint32_t i = 0; i < 480; ++i) { block[i * 2] = sampleAt(n + i, 0); block[i * 2 + 1] = sampleAt(n + i, 1); }
            n60_vd_ring_write(mem.data(), block.data(), 480, 1);
            n += 480;
            published.store(n);
            std::this_thread::yield();
        }
        done.store(true);
    });
    while (published.load() < 4096) std::this_thread::yield();  // the writer has started; bounded by its fixed work
    std::vector<float> out(300 * 2);
    uint64_t bad = 0, real = 0;
    // Read while the writer runs, then drain what is left: after `done` the ring holds far more than the prime level,
    // so audio is guaranteed to arrive however the threads were scheduled.
    bool finished = false;
    while (!finished) {
        finished = done.load();
        const uint32_t got = n60_vd_ring_read(&reader, out.data(), 300, 2);
        for (uint32_t k = 0; k < got; ++k) {
            if (std::fabs(out[k * 2 + 1] - (out[k * 2] + 0.001f)) > 1e-3f) ++bad;
            ++real;
        }
    }
    writer.join();
    CHECK(bad == 0, "no torn frames across threads");
    CHECK(real > 0, "audio arrived");
}

// Steering against a model of the driver clock. fill' = rate * ((1 + ppm) * scalar - 1).
struct SteerRun { double finalScalar; double tailMeanScalar; double maxAbsErrFrames; double settledAtSec; double minFill, maxFill; };

static SteerRun runSteer(double rate, double ppm, double seconds, double settleTol, bool noise) {
    const uint32_t target = static_cast<uint32_t>(rate * 0.02);  // 20 ms
    n60_vd_steer s;
    n60_vd_steer_init(&s, rate, target);
    double fill = target;
    Lcg rng{12345};
    const double dt = 0.25;
    SteerRun r{1.0, 1.0, 0, -1, fill, fill};
    double tailSum = 0; int tailCount = 0;
    const double p = ppm * 1e-6;
    for (double t = 0; t < seconds; t += dt) {
        fill += rate * dt * ((1.0 + p) * s.scalar - 1.0);
        const double measured = fill + (noise ? (rng.unit() - 0.5) * 8.0 : 0.0);  // mean over a 250 ms window of many reads: a few frames of jitter
        n60_vd_steer_update(&s, measured, dt);
        if (t > seconds - 10.0) { tailSum += s.scalar; ++tailCount; }
        const double err = std::fabs(fill - target);
        if (err > r.maxAbsErrFrames) r.maxAbsErrFrames = err;
        if (fill < r.minFill) r.minFill = fill;
        if (fill > r.maxFill) r.maxFill = fill;
        if (r.settledAtSec < 0 && std::fabs((s.scalar - 1.0) * 1e6 + ppm) < settleTol && err < rate * 0.001) r.settledAtSec = t + dt;
        if (r.settledAtSec >= 0 && (std::fabs((s.scalar - 1.0) * 1e6 + ppm) >= settleTol * 5)) r.settledAtSec = -1;
    }
    r.finalScalar = s.scalar;
    r.tailMeanScalar = tailCount ? tailSum / tailCount : s.scalar;
    return r;
}

static void testSteering() {
    const double offsets[] = {-200.0, -50.0, 0.0, 50.0, 200.0};
    for (double rate : kRates) {
        for (double ppm : offsets) {
            const SteerRun r = runSteer(rate, ppm, 30.0, 40.0, true);
            CHECK(r.settledAtSec > 0 && r.settledAtSec <= 10.0, "converges within 10 s for +-200 ppm");
            CHECK(std::fabs((r.tailMeanScalar - 1.0) * 1e6 + ppm) < 8.0, "scalar cancels the offset");
            CHECK(r.maxAbsErrFrames < rate * 0.003, "fill stays within 3 ms of the target while converging");
        }
        // 24 simulated hours: bounded fill, no excursion towards empty or the drop level.
        const SteerRun day = runSteer(rate, 180.0, 24.0 * 3600.0, 10.0, true);
        CHECK(day.minFill > 0.5 * rate * 0.02 && day.maxFill < 1.5 * rate * 0.02, "24 h fill stays inside its bounds");
        // Clamp: an offset beyond the authority cannot push the scalar past 1 +- 1000 ppm.
        n60_vd_steer s; n60_vd_steer_init(&s, rate, 100);
        for (int i = 0; i < 400; ++i) n60_vd_steer_update(&s, 1e7, 0.25);
        CHECK(s.scalar >= 1.0 - 1.0001e-3 && s.scalar <= 1.0 + 1.0001e-3, "scalar clamped");
    }
}

// The measured mean fill the control plane sees is a window average of the realtime reads.
static void testMeanFill() {
    auto mem = makeRing(2, 48000);
    n60_vd_ring_reader reader;
    n60_vd_ring_reader_attach(&reader, mem.data(), mem.size(), 256);
    uint64_t ps = 0, pc = 0;
    CHECK(n60_vd_ring_reader_mean_fill(&reader, &ps, &pc) < 0, "no samples yet");
    writeChunked(mem, 2, 0, 1000, 100);
    std::vector<float> out(100 * 2);
    n60_vd_ring_read(&reader, out.data(), 100, 2);  // fill 900 after
    n60_vd_ring_read(&reader, out.data(), 100, 2);  // 800
    CHECK(std::fabs(n60_vd_ring_reader_mean_fill(&reader, &ps, &pc) - 850.0) < 1e-9, "window mean");
    CHECK(n60_vd_ring_reader_mean_fill(&reader, &ps, &pc) < 0, "empty window");
}


// E36 S8: the processing-off forward. The front pair passes at the slewed gain at every rate, the rest is silent, the gain
// reaches its target in 20 ms (never a step), and a target of zero ends in exact silence.
static void testForward() {
    for (double rate : kRates) {
        const float step = n60_vd_forward_step_per_frame(rate);
        CHECK(std::fabs(step * 0.020 * rate - 1.0) < 1e-5, "20 ms slew");
        const uint32_t rampFrames = static_cast<uint32_t>(std::ceil(0.020 * rate)) + 2;
        const uint32_t total = rampFrames + 64;
        for (uint32_t inCh : {2u, 6u, 12u}) {
            for (uint32_t outCh : {1u, 2u, 6u}) {
                std::vector<float> in(static_cast<size_t>(total) * inCh), out(static_cast<size_t>(total) * outCh, 9.0f);
                for (uint32_t i = 0; i < total; ++i)
                    for (uint32_t c = 0; c < inCh; ++c) in[static_cast<size_t>(i) * inCh + c] = 0.5f + 0.01f * static_cast<float>(c);
                n60_vd_forward st;
                n60_vd_forward_init(&st);
                CHECK(n60_vd_forward_mix(&st, 0.25f, step, in.data(), inCh, out.data(), outCh, total) == 1, "audible");
                // Slew: the first frame is one step, never the full gain; the end is the target.
                const float first = outCh == 1 ? out[0] / (0.5f * (in[0] + in[1])) : out[0] / in[0];
                CHECK(first > 0.0f && first < 0.01f, "starts from silence");
                CHECK(std::fabs(st.gain - 0.25f) < 1e-6f, "reaches target");
                const size_t last = static_cast<size_t>(total - 1) * outCh;
                if (outCh == 1) CHECK(std::fabs(out[last] - 0.25f * 0.5f * (in[0] + in[1])) < 1e-6f, "mono mean at gain");
                else {
                    CHECK(std::fabs(out[last] - 0.25f * in[0]) < 1e-6f, "left at gain");
                    CHECK(std::fabs(out[last + 1] - 0.25f * in[1]) < 1e-6f, "right at gain");
                    for (uint32_t c = 2; c < outCh; ++c) CHECK(out[last + c] == 0.0f, "other lanes silent");
                }
                // Monotone, no step bigger than one slew step times the signal.
                for (uint32_t i = 1; i < total; ++i)
                    if (outCh >= 2) CHECK(std::fabs(out[static_cast<size_t>(i) * outCh] - out[static_cast<size_t>(i - 1) * outCh]) <= (step + 1e-6f) * 0.6f, "no step");
                // Down to zero: exact silence at the end, and the call reports it.
                std::vector<float> out2(static_cast<size_t>(total) * outCh, 9.0f);
                CHECK(n60_vd_forward_mix(&st, 0.0f, step, in.data(), inCh, out2.data(), outCh, total) == 0, "silent again");
                CHECK(st.gain == 0.0f && out2[last] == 0.0f, "exact zero");
            }
        }
    }
    // Clamp and invalid arguments.
    n60_vd_forward st;
    n60_vd_forward_init(&st);
    float in[2] = {1.0f, 1.0f}, out[2] = {0, 0};
    for (int i = 0; i < 4000; ++i) n60_vd_forward_mix(&st, 5.0f, 0.1f, in, 2, out, 2, 1);
    CHECK(st.gain == 1.0f, "target clamped to unity");
    n60_vd_forward_mix(&st, std::nanf(""), 0.5f, in, 2, out, 2, 1);
    CHECK(st.gain == 0.5f, "NaN target means zero");
    CHECK(n60_vd_forward_step_per_frame(0.0) == 0.0f, "invalid rate");
}


static void testForwardChunkedAndSplit() {
    // One ramp split across several calls equals the same ramp in one call; the split helper de-interleaves.
    const uint32_t frames = 1000;
    std::vector<float> in(frames * 2u, 0.5f), whole(frames * 2u), parts(frames * 2u);
    n60_vd_forward a, b;
    n60_vd_forward_init(&a);
    n60_vd_forward_init(&b);
    const float step = n60_vd_forward_step_per_frame(48000.0);
    n60_vd_forward_mix(&a, 1.0f, step, in.data(), 2, whole.data(), 2, frames);
    for (uint32_t done = 0; done < frames;) {
        const uint32_t n = (frames - done) < 128u ? (frames - done) : 128u;
        n60_vd_forward_mix(&b, 1.0f, step, in.data() + done * 2u, 2, parts.data() + done * 2u, 2, n);
        done += n;
    }
    for (size_t i = 0; i < whole.size(); ++i) CHECK(whole[i] == parts[i], "chunked ramp matches");
    std::vector<float> l(frames), r(frames);
    n60_vd_split_pair(whole.data(), l.data(), r.data(), frames);
    for (uint32_t i = 0; i < frames; ++i) CHECK(l[i] == whole[2u * i] && r[i] == whole[2u * i + 1u], "split pair");
}

// E36 S8b (G30): the routed forward. At every rate the ring reaches the routed DAC channels at the slewed gain, every other
// channel is exact zero, interleaved and non-interleaved buffers give the same result, and chunked calls equal one call.
static void testRoutedForward() {
    for (double rate : kRates) {
        const float step = n60_vd_forward_step_per_frame(rate);
        const uint32_t total = static_cast<uint32_t>(std::ceil(0.020 * rate)) + 66;
        const uint32_t inCh = 6;
        std::vector<float> in(static_cast<size_t>(total) * inCh);
        for (uint32_t i = 0; i < total; ++i)
            for (uint32_t c = 0; c < inCh; ++c) in[static_cast<size_t>(i) * inCh + c] = 0.1f * static_cast<float>(c + 1);
        // Front pair to DAC 4 and 5 of eight (a pair offset), plus centre to 2.
        const n60_vd_forward_route routes[3] = {{0, 4, 1.0f, 0}, {1, 5, 1.0f, 0}, {2, 2, 1.0f, 0}};
        std::vector<float> inter(static_cast<size_t>(total) * 8u, 9.0f);
        N60OutputBuffer one = {8, static_cast<uint32_t>(inter.size() * sizeof(float)), inter.data()};
        n60_vd_forward a;
        n60_vd_forward_init(&a);
        CHECK(n60_vd_forward_mix_routed(&a, 0.5f, step, in.data(), inCh, routes, 3, &one, 1, 0, total) == 1, "audible");
        const size_t last = static_cast<size_t>(total - 1) * 8u;
        CHECK(std::fabs(inter[last + 4] - 0.5f * 0.1f) < 1e-6f, "left on DAC 4");
        CHECK(std::fabs(inter[last + 5] - 0.5f * 0.2f) < 1e-6f, "right on DAC 5");
        CHECK(std::fabs(inter[last + 2] - 0.5f * 0.3f) < 1e-6f, "centre on DAC 2");
        for (uint32_t c : {0u, 1u, 3u, 6u, 7u}) CHECK(inter[last + c] == 0.0f, "unrouted channels exact zero");
        CHECK(inter[4] > 0.0f && inter[4] < 0.1f * 0.01f, "starts from silence (slew)");

        // Eight mono buffers, in two chunks: the same samples.
        std::vector<std::vector<float>> lanes(8, std::vector<float>(total, 9.0f));
        N60OutputBuffer eight[8];
        for (uint32_t c = 0; c < 8; ++c) eight[c] = {1, static_cast<uint32_t>(total * sizeof(float)), lanes[c].data()};
        n60_vd_forward b;
        n60_vd_forward_init(&b);
        const uint32_t half = total / 2;
        n60_vd_forward_mix_routed(&b, 0.5f, step, in.data(), inCh, routes, 3, eight, 8, 0, half);
        n60_vd_forward_mix_routed(&b, 0.5f, step, in.data() + static_cast<size_t>(half) * inCh, inCh, routes, 3, eight, 8, half,
                                  total - half);
        bool same = true;
        for (uint32_t i = 0; i < total; ++i)
            for (uint32_t c = 0; c < 8; ++c) same = same && lanes[c][i] == inter[static_cast<size_t>(i) * 8u + c];
        CHECK(same, "non-interleaved and chunked equal interleaved");

        // Down to zero: exact silence, reported.
        CHECK(n60_vd_forward_mix_routed(&a, 0.0f, step, in.data(), inCh, routes, 3, &one, 1, 0, total) == 0, "ends");
        CHECK(inter[last + 4] == 0.0f && a.gain == 0.0f, "exact zero");
    }
    // Zero routes: silence, but the gain still slews (so the forward can end).
    float in[2] = {1, 1}, out[4] = {9, 9, 9, 9};
    N60OutputBuffer buf = {2, sizeof out, out};
    n60_vd_forward st;
    n60_vd_forward_init(&st);
    n60_vd_forward_mix_routed(&st, 1.0f, 0.25f, in, 2, nullptr, 0, &buf, 1, 0, 1);
    CHECK(out[0] == 0.0f && out[1] == 0.0f && out[2] == 9.0f && st.gain == 0.25f, "no routes: block zeroed, gain slews");
    // Out-of-range routes and short buffers are skipped, never written past.
    const n60_vd_forward_route bad[2] = {{7, 0, 1.0f, 0}, {0, 9, 1.0f, 0}};
    n60_vd_forward_mix_routed(&st, 1.0f, 0.25f, in, 2, bad, 2, &buf, 1, 1, 1);
    CHECK(out[2] == 0.0f && out[3] == 0.0f, "bad routes skipped");
}

// E36 S8b (G30): the route builders follow the session's output map; active ways and subs never get the forward.
static void testForwardRouteBuilders() {
    n60_vd_forward_route r[N60_VD_FORWARD_MAX_ROUTES];
    CHECK(n60_vd_forward_routes_speaker(nullptr, 2, r, N60_VD_FORWARD_MAX_ROUTES) == 2 && r[0].outChannel == 0
              && r[1].ringChannel == 1 && r[1].outChannel == 1, "no map: channels 0 and 1");
    CHECK(n60_vd_forward_routes_speaker(nullptr, 1, r, N60_VD_FORWARD_MAX_ROUTES) == 2 && r[1].outChannel == 0
              && r[0].weight == 0.5f, "mono output: mean of the pair");
    // A pair offset with a sub: full range on 2 and 3, sub on 4.
    N60SpeakerOutputRouteDescriptor pair[3] = {{N60SpeakerOutputBusLeftFullRange, 2}, {N60SpeakerOutputBusRightFullRange, 3},
                                               {N60SpeakerOutputBusSubMono, 4}};
    N60SameDeviceOutputMap map;
    CHECK(N60SameDeviceOutputMapCompile(6, pair, 3, &map), "compile pair map");
    uint32_t n = n60_vd_forward_routes_speaker(&map, 6, r, N60_VD_FORWARD_MAX_ROUTES);
    CHECK(n == 2 && r[0].ringChannel == 0 && r[0].outChannel == 2 && r[1].ringChannel == 1 && r[1].outChannel == 3,
          "full range follows the map; the sub gets nothing");
    // Active two-way: no full-range bus, so the forward is silent (protection).
    N60SpeakerOutputRouteDescriptor active[4] = {{N60SpeakerOutputBusLeftLow, 0}, {N60SpeakerOutputBusRightLow, 1},
                                                 {N60SpeakerOutputBusLeftHigh, 2}, {N60SpeakerOutputBusRightHigh, 3}};
    CHECK(N60SameDeviceOutputMapCompile(4, active, 4, &map), "compile active map");
    CHECK(n60_vd_forward_routes_speaker(&map, 4, r, N60_VD_FORWARD_MAX_ROUTES) == 0, "active ways never forwarded");

    // N-channel: 5.1 ring, 5.1 programme mapped with an offset of two; LFE included, subs not.
    N60ProgramChannelLayout layout;
    std::memset(&layout, 0, sizeof layout);
    const N60ProgramChannelRole roles[6] = {N60ProgramChannelRoleFrontLeft, N60ProgramChannelRoleFrontRight,
                                            N60ProgramChannelRoleFrontCenter, N60ProgramChannelRoleLowFrequencyEffects,
                                            N60ProgramChannelRoleSideLeft, N60ProgramChannelRoleSideRight};
    layout.channelCount = 6;
    for (uint32_t c = 0; c < 6; ++c) layout.channels[c] = roles[c];
    // The programme in another order than the ring: the builder matches roles, not indices.
    N60ProgramChannelLayout program = layout;
    std::swap(program.channels[0], program.channels[4]);
    N60LiveNChannelOutputMap out;
    std::memset(&out, 0, sizeof out);
    out.valid = true;
    out.physicalChannelCount = 10;
    out.programLayout = program;
    for (uint32_t p = 0; p < 6; ++p) out.physicalChannelForProgram[p] = p + 2;
    n = n60_vd_forward_routes_nchannel(&layout, &program, &out, r, N60_VD_FORWARD_MAX_ROUTES);
    CHECK(n == 6, "every role forwarded");
    // Bass managed (mains high-passed above a sub on 9): the mains get the full range, as the tap pass-through gives them;
    // the sub output never gets the forward.
    out.bassManagementEnabled = true;
    out.subwooferCount = 1;
    out.physicalChannelForSubwoofer[0] = 9;
    n = n60_vd_forward_routes_nchannel(&layout, &program, &out, r, N60_VD_FORWARD_MAX_ROUTES);
    CHECK(n == 6, "bass-managed mains forwarded");
    for (uint32_t i = 0; i < n; ++i) CHECK(r[i].outChannel != 9, "never to the sub output");
    for (uint32_t i = 0; i < n; ++i)
        CHECK(layout.channels[r[i].ringChannel] == program.channels[r[i].outChannel - 2], "role to its own physical channel");

    // Routed: FL on one lane (6), FR on two lanes (a two-way, 7 and 8), a sub lane (9) for C.
    std::memset(&out, 0, sizeof out);
    out.valid = true;
    out.physicalChannelCount = 10;
    out.routedLaneCount = 4;
    const uint32_t phys[4] = {6, 7, 8, 9}, prog[4] = {0, 1, 1, 2};
    for (uint32_t lane = 0; lane < 4; ++lane) {
        out.physicalChannelForRoutedLane[lane] = phys[lane];
        out.routedLaneProgramChannel[lane] = prog[lane];
    }
    out.routedLaneIsSub[3] = 1;
    n = n60_vd_forward_routes_nchannel(&layout, &layout, &out, r, N60_VD_FORWARD_MAX_ROUTES);
    CHECK(n == 1 && r[0].ringChannel == 0 && r[0].outChannel == 6, "only the single-lane full-range role is forwarded");
}

// E36 S12: the DAC that reads the ring writes only its own channels of a group's flattened set.
static void testForwardRouteWindow() {
    n60_vd_forward_route r[4] = {{0, 0, 1.0f, 0}, {1, 4, 1.0f, 0}, {1, 5, 0.5f, 0}, {0, 8, 1.0f, 0}};
    CHECK(n60_vd_forward_routes_window(r, 4, 4, 4) == 2, "only the window's routes remain");
    CHECK(r[0].ringChannel == 1 && r[0].outChannel == 0 && r[1].outChannel == 1 && r[1].weight == 0.5f,
          "renumbered from the window's first channel, in order");
    n60_vd_forward_route first[2] = {{0, 1, 1.0f, 0}, {1, 4, 1.0f, 0}};
    CHECK(n60_vd_forward_routes_window(first, 2, 0, 4) == 1 && first[0].outChannel == 1, "the window end is exclusive");
    CHECK(n60_vd_forward_routes_window(first, 1, 0, 0) == 0, "an empty window keeps nothing");
    CHECK(n60_vd_forward_routes_window(nullptr, 3, 0, 4) == 0, "null routes");
}

int main() {
    testGeometry();
    for (double rate : kRates)
        for (uint32_t ch : kChannels) testStreaming(rate, ch);
    testChannelMapping();
    testLargeCallbacks();
    testUnderrunAndPrime();
    testDropAndEpoch();
    testPrimeFollowsWriteBlock();
    testLargeBlockLoop();
    testThreads();
    testSteering();
    testMeanFill();
    testForward();
    testForwardChunkedAndSplit();
    testRoutedForward();
    testForwardRouteBuilders();
    testForwardRouteWindow();
    if (failures) { std::fprintf(stderr, "%d failures\n", failures); return 1; }
    std::puts("vd ring tests passed");
    return 0;
}
