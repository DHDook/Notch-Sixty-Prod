// E21 S15 part 3d (G94): the spectrogram ring, colour map, bit-activity meter and the analysis sample-ring helpers,
// at the eight standard rates. Mirrors the Swift tests the maths moved from (SpectrogramBitActivityTests).
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/measure.h"

static int failures = 0;
#define CHECK(cond, ...)                                              \
    do {                                                              \
        if (!(cond)) {                                                \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            std::fprintf(stderr, __VA_ARGS__);                        \
            std::fprintf(stderr, "\n");                               \
            ++failures;                                               \
        }                                                             \
    } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

static std::vector<float> sine(double f, double a, double rate, size_t count, size_t offset = 0) {
    std::vector<float> x(count);
    for (size_t i = 0; i < count; ++i) x[i] = static_cast<float>(a * std::sin(2 * kPi * f * double(i + offset) / rate));
    return x;
}

static n60_measure_live_spectrogram_info info(const n60_measure_live_spectrogram *s) {
    n60_measure_live_spectrogram_info i{};
    i.struct_size = sizeof i;
    n60_measure_live_spectrogram_get_info(s, &i);
    return i;
}

static uint32_t peakRow(const n60_measure_live_spectrogram *s, uint64_t column) {
    const uint8_t *image = n60_measure_live_spectrogram_image(s);
    const uint8_t *c = image + (column % N60_MEASURE_LIVE_SPECTROGRAM_COLUMNS) * N60_MEASURE_LIVE_SPECTROGRAM_ROWS;
    uint32_t best = 0;
    for (uint32_t r = 1; r < N60_MEASURE_LIVE_SPECTROGRAM_ROWS; ++r) {
        if (c[r] > c[best]) best = r;
    }
    return best;
}

static void testArguments() {
    n60_measure_live_spectrogram *s = nullptr;
    CHECK(n60_measure_live_spectrogram_create(48000, 10, nullptr) == N60_MEASURE_ERR_ARGUMENT, "null out");
    CHECK(n60_measure_live_spectrogram_create(0, 10, &s) == N60_MEASURE_ERR_ARGUMENT && s == nullptr, "zero rate");
    CHECK(n60_measure_live_spectrogram_create(NAN, 10, &s) == N60_MEASURE_ERR_ARGUMENT, "NaN rate");
    CHECK(n60_measure_live_spectrogram_create(1e6, 10, &s) == N60_MEASURE_ERR_ARGUMENT, "rate above 768 kHz");
    CHECK(n60_measure_live_spectrogram_create(48000, 0, &s) == N60_MEASURE_ERR_ARGUMENT, "zero window");
    n60_measure_bit_activity *b = nullptr;
    CHECK(n60_measure_bit_activity_create(0, &b) == N60_MEASURE_ERR_ARGUMENT, "no channels");
    CHECK(n60_measure_bit_activity_create(N60_MEASURE_BIT_ACTIVITY_MAX_CHANNELS + 1, &b) == N60_MEASURE_ERR_ARGUMENT,
          "too many channels");
    CHECK(n60_measure_bit_activity_create(2, &b) == N60_MEASURE_OK, "two channels");
    float x = 0.5f;
    CHECK(n60_measure_bit_activity_push(b, 2, &x, 1, 1) == N60_MEASURE_ERR_ARGUMENT, "channel out of range");
    n60_measure_bit_activity_channel c{};
    CHECK(n60_measure_bit_activity_readout(b, 0, &c) == N60_MEASURE_ERR_ARGUMENT, "struct_size unset");
    n60_measure_bit_activity_destroy(b);
    CHECK(n60_measure_live_spectrogram_row_for_hz(20, 20000, 192, 10) == -1, "below range");
    CHECK(n60_measure_live_spectrogram_row_for_hz(20, 20000, 192, 30000) == -1, "above range");
    CHECK(n60_measure_live_spectrogram_row_for_hz(20, 20000, 192, 20) == 0, "bottom row");
    CHECK(n60_measure_live_spectrogram_row_for_hz(20, 20000, 192, 20000) == 191, "top row");
    CHECK(n60_measure_live_spectrogram_column_end_sample(0, 8192, 1000) == 9000, "first column end");
    CHECK(n60_measure_live_spectrogram_column_end_sample(3, 8192, 1000) == 12000, "fourth column end");
}

// A 440 Hz tone and then 3 kHz: each column's peak row sits on the tone that filled it, at every rate.
static void testTonesLandOnTheirRows() {
    for (double rate : kRates) {
        n60_measure_live_spectrogram *s = nullptr;
        CHECK(n60_measure_live_spectrogram_create(rate, 10, &s) == N60_MEASURE_OK, "create at %g", rate);
        const auto in = info(s);
        CHECK(in.rows == N60_MEASURE_LIVE_SPECTROGRAM_ROWS && in.columns == N60_MEASURE_LIVE_SPECTROGRAM_COLUMNS, "size");
        CHECK(in.fft_size == n60_measure_analyser_fft_size(rate), "fft size at %g", rate);
        CHECK(in.max_hz == std::fmin(20000.0, rate * 0.45), "max Hz at %g", rate);
        const size_t half = static_cast<size_t>(rate * 0.5);
        auto a = sine(440, 0.5, rate, half);
        auto b = sine(3000, 0.5, rate, half, half);
        n60_measure_live_spectrogram_push_stereo(s, a.data(), 1, a.data(), 1, a.size());
        const uint64_t afterA = n60_measure_live_spectrogram_total_columns(s);
        n60_measure_live_spectrogram_push_stereo(s, b.data(), 1, b.data(), 1, b.size());
        const uint64_t total = n60_measure_live_spectrogram_total_columns(s);
        CHECK(afterA > 2 && total > afterA + 2, "columns at %g (%llu, %llu)", rate, (unsigned long long)afterA,
              (unsigned long long)total);
        for (uint64_t c = 0; c < afterA; ++c) {
            const double hz = n60_measure_live_spectrogram_row_centre_hz(in.min_hz, in.max_hz, in.rows, peakRow(s, c));
            CHECK(std::fabs(hz - 440) <= 440 * 0.04 + in.bin_hz, "440 Hz column %llu at %g reads %g",
                  (unsigned long long)c, rate, hz);
        }
        // Columns ending a full transform after the switch hold only 3 kHz.
        for (uint64_t c = afterA; c < total; ++c) {
            if (n60_measure_live_spectrogram_column_end_sample(c, in.fft_size, in.hop) < half + in.fft_size) continue;
            const double hz = n60_measure_live_spectrogram_row_centre_hz(in.min_hz, in.max_hz, in.rows, peakRow(s, c));
            CHECK(std::fabs(hz - 3000) <= 3000 * 0.04 + in.bin_hz, "3 kHz column at %g reads %g", rate, hz);
        }
        // A -6 dBFS tone reads -6 dB within the Hann scalloping loss (1.5 dB): byte (100 - 6) / 100 x 255, about 240.
        const uint8_t *col = n60_measure_live_spectrogram_image(s) + ((total - 1) % in.columns) * in.rows;
        const uint8_t top = *std::max_element(col, col + in.rows);
        CHECK(top >= 235 && top <= 242, "-6 dBFS tone byte %u at %g", top, rate);
        n60_measure_live_spectrogram_destroy(s);
    }
}

// Pushing in uneven chunks, through a strided frame layout, gives the same image as one block.
static void testChunkingAndStride() {
    const double rate = 96000;
    n60_measure_live_spectrogram *a = nullptr, *b = nullptr;
    n60_measure_live_spectrogram_create(rate, 10, &a);
    n60_measure_live_spectrogram_create(rate, 10, &b);
    auto x = sine(1000, 0.7, rate, static_cast<size_t>(rate * 0.3));
    n60_measure_live_spectrogram_push_stereo(a, x.data(), 1, x.data(), 1, x.size());
    std::vector<float> frames(x.size() * 4);
    for (size_t i = 0; i < x.size(); ++i) {
        frames[i * 4 + 2] = x[i];
        frames[i * 4 + 3] = x[i];
    }
    size_t at = 0, step = 37;
    while (at < x.size()) {
        const size_t n = std::min(step, x.size() - at);
        n60_measure_live_spectrogram_push_stereo(b, &frames[at * 4 + 2], 4, &frames[at * 4 + 3], 4, n);
        at += n;
        step = step * 7 % 1013 + 1;
    }
    CHECK(n60_measure_live_spectrogram_total_columns(a) == n60_measure_live_spectrogram_total_columns(b), "same columns");
    CHECK(std::equal(n60_measure_live_spectrogram_image(a),
                     n60_measure_live_spectrogram_image(a) + N60_MEASURE_LIVE_SPECTROGRAM_ROWS * N60_MEASURE_LIVE_SPECTROGRAM_COLUMNS,
                     n60_measure_live_spectrogram_image(b)),
          "same image");
    const uint8_t *before = n60_measure_live_spectrogram_image(a);
    auto more = sine(1000, 0.7, rate, static_cast<size_t>(rate * 12));
    n60_measure_live_spectrogram_push_stereo(a, more.data(), 1, more.data(), 1, more.size());
    CHECK(n60_measure_live_spectrogram_total_columns(a) > N60_MEASURE_LIVE_SPECTROGRAM_COLUMNS, "ring wrapped");
    CHECK(n60_measure_live_spectrogram_image(a) == before, "image never moves");
    n60_measure_live_spectrogram_reset(a);
    CHECK(n60_measure_live_spectrogram_total_columns(a) == 0, "reset clears columns");
    n60_measure_live_spectrogram_destroy(a);
    n60_measure_live_spectrogram_destroy(b);
}

static void testWindowHopAndSilence() {
    for (double rate : kRates) {
        n60_measure_live_spectrogram *s10 = nullptr, *s60 = nullptr;
        n60_measure_live_spectrogram_create(rate, 10, &s10);
        n60_measure_live_spectrogram_create(rate, 60, &s60);
        CHECK(std::fabs(double(info(s60).hop) / double(info(s10).hop) - 6) < 0.01, "hop ratio at %g", rate);
        std::vector<float> zero(static_cast<size_t>(rate * 0.5), 0.0f);
        n60_measure_live_spectrogram_push_stereo(s10, zero.data(), 1, zero.data(), 1, zero.size());
        const uint8_t *img = n60_measure_live_spectrogram_image(s10);
        CHECK(*std::max_element(img, img + N60_MEASURE_LIVE_SPECTROGRAM_ROWS * N60_MEASURE_LIVE_SPECTROGRAM_COLUMNS) == 0,
              "silence at the floor at %g", rate);
        n60_measure_live_spectrogram_destroy(s10);
        n60_measure_live_spectrogram_destroy(s60);
    }
}

static void testColourAndRGBA() {
    uint8_t lut[768];
    n60_measure_live_spectrogram_colour_map(lut);
    CHECK(lut[0] == 68 && lut[1] == 1 && lut[2] == 84, "first anchor");
    CHECK(lut[765] == 253 && lut[766] == 231 && lut[767] == 37, "last anchor");
    double last = -1;
    for (int i = 0; i < 256; i += 8) {
        const double luma = 0.2126 * lut[i * 3] + 0.7152 * lut[i * 3 + 1] + 0.0722 * lut[i * 3 + 2];
        CHECK(luma > last, "luma rises at %d", i);
        last = luma;
    }
    // A 3 x 2 ring with one column written: that column draws at the left, unwritten ones draw level 0.
    const uint8_t image[6] = {255, 0, 0, 0, 0, 0};
    uint8_t rgba[24];
    CHECK(n60_measure_live_spectrogram_rgba(image, 2, 3, 1, rgba) == N60_MEASURE_OK, "rgba");
    // Row 0 (lowest) is at the bottom: pixel (x 0, y 1).
    CHECK(rgba[(1 * 3 + 0) * 4] == 253 && rgba[(1 * 3 + 0) * 4 + 3] == 255, "written low row");
    CHECK(rgba[(0 * 3 + 1) * 4] == 68, "unwritten column at level 0");
    // Wrapped: total 4 of 3, oldest is column 1, so column 0 (holding 255 at row 0) draws rightmost.
    n60_measure_live_spectrogram_rgba(image, 2, 3, 4, rgba);
    CHECK(rgba[(1 * 3 + 2) * 4] == 253, "newest column on the right after wrap");
    CHECK(n60_measure_live_spectrogram_rgba(nullptr, 2, 3, 1, rgba) == N60_MEASURE_ERR_ARGUMENT, "null image");
}

static std::vector<float> quantised(int bits, double gain, size_t count, double rate) {
    const double levels = double(1 << (bits - 1));
    uint64_t s = 0x9E3779B97F4A7C15ull;
    std::vector<float> x(count);
    for (size_t i = 0; i < count; ++i) {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17;
        const double noise = double(s >> 11) / double(uint64_t(1) << 53) * 2 - 1;
        const double v = 0.6 * std::sin(2 * kPi * 997 * double(i) / rate) + 0.3 * noise;
        x[i] = static_cast<float>(std::round(v * levels) / levels * gain);
    }
    return x;
}

static n60_measure_bit_activity_channel readout(n60_measure_bit_activity *b, uint32_t c) {
    n60_measure_bit_activity_channel r{};
    r.struct_size = sizeof r;
    n60_measure_bit_activity_readout(b, c, &r);
    return r;
}

static void testBitActivity() {
    const double gain = std::pow(10.0, -0.5 / 20);
    for (double rate : kRates) {
        n60_measure_bit_activity *b = nullptr;
        n60_measure_bit_activity_create(2, &b);
        auto x = quantised(16, 1, static_cast<size_t>(rate * 0.5), rate);
        n60_measure_bit_activity_push(b, 0, x.data(), 1, x.size());
        auto r = readout(b, 0);
        CHECK(r.verdict == N60_MEASURE_BIT_VERDICT_EXACT && r.verdict_bits == 16, "16-bit exact at %g", rate);
        CHECK((r.toggled_mask & 0xFF) == 0 && (r.toggled_mask >> 8) == 0xFFFF, "mask at %g", rate);
        CHECK(readout(b, 1).verdict == N60_MEASURE_BIT_VERDICT_SILENT, "other channel silent");
        n60_measure_bit_activity_reset(b);
        auto y = quantised(16, gain, static_cast<size_t>(rate * 0.5), rate);
        n60_measure_bit_activity_push(b, 1, y.data(), 1, y.size());
        r = readout(b, 1);
        CHECK(r.verdict == N60_MEASURE_BIT_VERDICT_SCALED && r.verdict_bits == 16, "scaled at %g (%d, %d)", rate,
              r.verdict, r.verdict_bits);
        CHECK(r.has_scaled_step && r.toggled_mask == 0xFFFFFF, "scaled step and full mask at %g", rate);
        CHECK(readout(b, 0).samples == 0, "reset cleared channel 0");
        n60_measure_bit_activity_destroy(b);
    }
    n60_measure_bit_activity *b = nullptr;
    n60_measure_bit_activity_create(1, &b);
    auto x = quantised(24, 1, 48000, 48000);
    n60_measure_bit_activity_push(b, 0, x.data(), 1, x.size());
    auto r = readout(b, 0);
    CHECK(r.verdict == N60_MEASURE_BIT_VERDICT_EXACT && r.verdict_bits == 24, "full 24-bit is not scaled");
    n60_measure_bit_activity_destroy(b);
    CHECK(n60_measure_bit_fixed_point(1.0f) == 8388607, "clamp high");
    CHECK(n60_measure_bit_fixed_point(-1.0f) == -8388608, "minus one");
    CHECK(n60_measure_bit_fixed_point(0.5f / 8388608.0f) == 1, "half LSB rounds away from zero");
    CHECK(n60_measure_bit_fixed_point(NAN) == 0, "NaN reads zero");
}

static void testRings() {
    std::vector<float> ring(10, 0.0f);
    std::vector<float> src(25);
    for (size_t i = 0; i < src.size(); ++i) src[i] = float(i);
    uint64_t w = n60_measure_ring_append(ring.data(), 10, 7, src.data(), 4);  // wraps
    CHECK(w == 1 && ring[7] == 0 && ring[9] == 2 && ring[0] == 3, "append wraps");
    w = n60_measure_ring_append(ring.data(), 10, w, src.data(), 25);  // longer than the ring
    CHECK(w == 6, "write after long block");
    std::vector<float> out(10);
    n60_measure_ring_copy(ring.data(), 10, n60_measure_ring_latest_start(10, w, 10), 10, out.data());
    for (int i = 0; i < 10; ++i) CHECK(out[size_t(i)] == float(15 + i), "newest ten in order at %d", i);
    CHECK(n60_measure_ring_latest_start(10, 3, 5) == 8, "latest start wraps");
    std::vector<float> a(100), b(100);
    for (size_t i = 0; i < 100; ++i) { a[i] = float(i); b[i] = -float(i); }
    std::vector<float> oa(10), ob(10);
    const uint64_t n = n60_measure_ring_decimate_pair(a.data(), b.data(), 100, 50, 100, 40, 10, oa.data(), ob.data());
    CHECK(n == 10 && oa[0] == 10 && oa[1] == 14 && ob[9] == -46, "decimate newest 40 to 10 (%g %g %g)", oa[0], oa[1],
          ob[9]);
    CHECK(n60_measure_ring_decimate_pair(a.data(), b.data(), 100, 0, 0, 40, 10, oa.data(), ob.data()) == 0, "empty");
    const float inter[6] = {1, 2, 3, 4, 5, 6};
    float d[2];
    n60_measure_deinterleave(inter, 3, 2, 2, d);
    CHECK(d[0] == 3 && d[1] == 6, "deinterleave");
}

// G110 (part 3d review): a non-finite sample reads as silence in the spectrogram ring and the bit meter, and the block
// push gives the same image for every chunking at every standard rate.
static void testNonFiniteAndBlocks() {
    CHECK(n60_measure_bit_fixed_point(NAN) == 0, "NaN reads 0");
    CHECK(n60_measure_bit_fixed_point(INFINITY) == 8388607, "+inf clamps");
    CHECK(n60_measure_bit_fixed_point(-INFINITY) == -8388608, "-inf clamps");
    for (double rate : kRates) {
        n60_measure_live_spectrogram *a = nullptr, *b = nullptr, *c = nullptr;
        CHECK(n60_measure_live_spectrogram_create(rate, 10, &a) == N60_MEASURE_OK, "create a at %g", rate);
        CHECK(n60_measure_live_spectrogram_create(rate, 10, &b) == N60_MEASURE_OK, "create b at %g", rate);
        CHECK(n60_measure_live_spectrogram_create(rate, 10, &c) == N60_MEASURE_OK, "create c at %g", rate);
        auto x = sine(997, 0.5, rate, static_cast<size_t>(rate * 0.25));
        auto dirty = x;
        auto clean = x;
        for (size_t i = 100; i < dirty.size(); i += 977) {
            dirty[i] = (i / 977) % 2 ? NAN : INFINITY;
            clean[i] = 0;
        }
        // Left carries the non-finite samples, right is `clean`: their mean is not finite and must store 0, as `clean`.
        n60_measure_live_spectrogram_push_stereo(a, dirty.data(), 1, clean.data(), 1, dirty.size());
        n60_measure_live_spectrogram_push_stereo(b, clean.data(), 1, clean.data(), 1, clean.size());
        size_t at = 0, step = 1;
        while (at < clean.size()) {
            const size_t n = std::min(step, clean.size() - at);
            n60_measure_live_spectrogram_push_stereo(c, &clean[at], 1, &clean[at], 1, n);
            at += n;
            step = step * 5 % 4099 + 1;
        }
        const size_t cells = static_cast<size_t>(N60_MEASURE_LIVE_SPECTROGRAM_ROWS) * N60_MEASURE_LIVE_SPECTROGRAM_COLUMNS;
        CHECK(n60_measure_live_spectrogram_total_columns(a) == n60_measure_live_spectrogram_total_columns(b) &&
                  n60_measure_live_spectrogram_total_columns(b) == n60_measure_live_spectrogram_total_columns(c),
              "same columns at %g", rate);
        CHECK(std::equal(n60_measure_live_spectrogram_image(a), n60_measure_live_spectrogram_image(a) + cells,
                         n60_measure_live_spectrogram_image(b)),
              "non-finite reads as silence at %g", rate);
        CHECK(std::equal(n60_measure_live_spectrogram_image(b), n60_measure_live_spectrogram_image(b) + cells,
                         n60_measure_live_spectrogram_image(c)),
              "chunked block push matches at %g", rate);
        // Pin the block path against the old per-sample push: one frame per call.
        n60_measure_live_spectrogram *d = nullptr;
        CHECK(n60_measure_live_spectrogram_create(rate, 10, &d) == N60_MEASURE_OK, "create d at %g", rate);
        for (size_t i = 0; i < clean.size(); ++i) {
            n60_measure_live_spectrogram_push_stereo(d, &clean[i], 1, &clean[i], 1, 1);
        }
        CHECK(n60_measure_live_spectrogram_total_columns(d) == n60_measure_live_spectrogram_total_columns(b) &&
                  std::equal(n60_measure_live_spectrogram_image(b), n60_measure_live_spectrogram_image(b) + cells,
                             n60_measure_live_spectrogram_image(d)),
              "single-frame push matches the block push at %g", rate);
        n60_measure_live_spectrogram_destroy(a);
        n60_measure_live_spectrogram_destroy(b);
        n60_measure_live_spectrogram_destroy(c);
        n60_measure_live_spectrogram_destroy(d);
    }
}

int main() {
    testArguments();
    testNonFiniteAndBlocks();
    testTonesLandOnTheirRows();
    testChunkingAndStride();
    testWindowHopAndSilence();
    testColourAndRGBA();
    testBitActivity();
    testRings();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("n60core_measure_spectrogram: ok\n");
    return 0;
}
