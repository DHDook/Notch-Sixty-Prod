// Spectrogram ring, colour map, bit activity and the analysis sample rings (E21 S15 part 3d, gap G94; measure ABI v15).
//
// The maths the shell's SpectrogramBitActivity.swift (E33 S9 design note 18, D2 and D3) and the ring helpers of
// WideSessionAnalysis.swift used to hold. Swift now gathers the samples, calls these and draws the result. The
// derivations are in n60/measure.h: a periodic Hann window and a one-sided power spectrum scaled so a full-scale sine
// reads 0 dBFS, log-spaced rows, the viridis anchor colours (published matplotlib colour map, CC0), and a 24-bit
// fixed-point word with a least-squares lattice fit for gain-scaled shorter words.
//
// Threading and memory: worker thread only. create allocates everything (std::vector; under -fno-exceptions an
// out-of-memory ends the process, as the other offline measurement maths) and the spectrum plan (its own status is
// returned); push, readout, copy and reset allocate nothing and never block. Deterministic: fixed order, no threads.
// Non-finite input (E21 S15 part 3f, G110): the spectrogram ring stores 0 for a NaN or infinite sample, so one bad
// sample cannot poison fft_size columns; the bit meter reads NaN as 0 and an infinity as the clamped full-scale word.
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <new>
#include <vector>

#include "n60/measure.h"

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr uint32_t kRows = N60_MEASURE_LIVE_SPECTROGRAM_ROWS;
constexpr uint32_t kColumns = N60_MEASURE_LIVE_SPECTROGRAM_COLUMNS;
constexpr float kFloorDB = static_cast<float>(N60_MEASURE_LIVE_SPECTROGRAM_FLOOR_DB);
constexpr uint32_t kWindow = N60_MEASURE_BIT_ACTIVITY_WINDOW;

bool validRate(double rate) { return std::isfinite(rate) && rate > 0 && rate <= 768000.0; }

}  // namespace

struct n60_measure_live_spectrogram {
    double sampleRate = 0;
    uint64_t fftSize = 0;
    uint64_t hop = 1;
    double maxHz = 0;
    std::vector<uint32_t> rowLow;
    std::vector<uint32_t> rowHigh;
    std::vector<float> hann;
    double scale = 0;
    std::vector<float> samples;
    std::vector<float> work;
    std::vector<double> power;
    std::vector<uint8_t> image;
    n60_measure_spectrum_plan *plan = nullptr;
    uint64_t write = 0;
    uint64_t total = 0;
    uint64_t sinceColumn = 0;
    uint64_t totalColumns = 0;

    void writeColumn() {
        const uint64_t n = fftSize;
        const uint64_t tail = n - write;
        for (uint64_t i = 0; i < tail; ++i) work[i] = samples[write + i] * hann[i];
        for (uint64_t i = 0; i < write; ++i) work[tail + i] = samples[i] * hann[tail + i];
        n60_measure_spectrum_plan_power(plan, work.data(), power.data());
        uint8_t *column = image.data() + (totalColumns % kColumns) * kRows;
        for (uint32_t r = 0; r < kRows; ++r) {
            double peak = 0;
            for (uint32_t k = rowLow[r]; k <= rowHigh[r]; ++k) {
                if (power[k] > peak) peak = power[k];
            }
            const float db = peak > 0 ? static_cast<float>(10 * std::log10(peak * scale)) : kFloorDB;
            const float level = std::fmin(std::fmax((db - kFloorDB) / -kFloorDB, 0.0f), 1.0f);
            column[r] = static_cast<uint8_t>(std::lround(level * 255.0f));
        }
        ++totalColumns;
    }

    // Block push (G110): the frames up to the next column boundary (or the ring's end) are copied in one run, then
    // the column is written; the same columns come out as a sample-by-sample push.
    void pushStereo(const float *left, uint64_t leftStride, const float *right, uint64_t rightStride, uint64_t frames) {
        uint64_t done = 0;
        while (done < frames) {
            // Samples until this push could complete a column: hop - sinceColumn once hop is due, and never fewer
            // than needed to reach fftSize in total.
            uint64_t untilHop = sinceColumn >= hop ? 1 : hop - sinceColumn;
            if (total < fftSize) untilHop = std::max(untilHop, fftSize - total);
            uint64_t run = std::min(frames - done, untilHop);
            run = std::min(run, fftSize - write);
            const float *l = left + done * leftStride;
            const float *r = right + done * rightStride;
            float *dst = samples.data() + write;
            for (uint64_t i = 0; i < run; ++i) {
                const float v = 0.5f * (l[i * leftStride] + r[i * rightStride]);
                dst[i] = std::isfinite(v) ? v : 0.0f;
            }
            write += run;
            if (write == fftSize) write = 0;
            total += run;
            sinceColumn += run;
            done += run;
            if (sinceColumn >= hop && total >= fftSize) {
                sinceColumn = 0;
                writeColumn();
            }
        }
    }
};

extern "C" {

int32_t n60_measure_live_spectrogram_create(double sample_rate, double window_seconds, n60_measure_live_spectrogram **out) {
    if (out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    *out = nullptr;
    if (!validRate(sample_rate) || !std::isfinite(window_seconds) || window_seconds <= 0) return N60_MEASURE_ERR_ARGUMENT;
    auto *s = new (std::nothrow) n60_measure_live_spectrogram;
    if (s == nullptr) return N60_MEASURE_ERR_ALLOC;
    const uint64_t n = n60_measure_analyser_fft_size(sample_rate);
    const int32_t planStatus = n60_measure_spectrum_plan_create(n, &s->plan);
    if (planStatus != N60_MEASURE_OK) {
        delete s;
        return planStatus;
    }
    s->sampleRate = sample_rate;
    s->fftSize = n;
    const double hop = std::round(window_seconds * sample_rate / kColumns);
    s->hop = hop >= 1 ? static_cast<uint64_t>(hop) : 1;
    s->maxHz = std::fmin(20000.0, sample_rate * 0.45);
    const double minHz = N60_MEASURE_LIVE_SPECTROGRAM_MIN_HZ;
    const double binHz = sample_rate / static_cast<double>(n);
    const double ratio = std::pow(s->maxHz / minHz, 1.0 / (kRows - 1));
    const double root = std::sqrt(ratio);
    const int64_t top = static_cast<int64_t>(n / 2) - 1;
    s->rowLow.resize(kRows);
    s->rowHigh.resize(kRows);
    for (uint32_t r = 0; r < kRows; ++r) {
        const double centre = minHz * std::pow(ratio, static_cast<double>(r));
        const int64_t lo = static_cast<int64_t>(std::floor(centre / root / binHz));
        const int64_t hi = static_cast<int64_t>(std::ceil(centre * root / binHz));
        const int64_t low = std::min(std::max<int64_t>(lo, 1), top);
        s->rowLow[r] = static_cast<uint32_t>(low);
        s->rowHigh[r] = static_cast<uint32_t>(std::min(std::max(hi, low), top));
    }
    s->hann.resize(n);
    double windowSum = 0;  // G110: summed in double (the float sum drifted by about 1e-6 at 64k points)
    for (uint64_t i = 0; i < n; ++i) {
        s->hann[i] = static_cast<float>(0.5 - 0.5 * std::cos(2 * kPi * static_cast<double>(i) / static_cast<double>(n)));
        windowSum += static_cast<double>(s->hann[i]);
    }
    const double inv = 1.0 / windowSum;
    s->scale = 4 * inv * inv;
    s->samples.assign(n, 0.0f);
    s->work.assign(n, 0.0f);
    s->power.assign(n / 2 + 1, 0.0);
    s->image.assign(static_cast<size_t>(kRows) * kColumns, 0);
    *out = s;
    return N60_MEASURE_OK;
}

void n60_measure_live_spectrogram_destroy(n60_measure_live_spectrogram *spectrogram) {
    if (spectrogram == nullptr) return;
    n60_measure_spectrum_plan_destroy(spectrogram->plan);
    delete spectrogram;
}

void n60_measure_live_spectrogram_reset(n60_measure_live_spectrogram *s) {
    if (s == nullptr) return;
    std::fill(s->samples.begin(), s->samples.end(), 0.0f);
    std::fill(s->image.begin(), s->image.end(), uint8_t{0});
    s->write = 0;
    s->total = 0;
    s->sinceColumn = 0;
    s->totalColumns = 0;
}

int32_t n60_measure_live_spectrogram_get_info(const n60_measure_live_spectrogram *s, n60_measure_live_spectrogram_info *info) {
    if (s == nullptr || info == nullptr || info->struct_size < sizeof(n60_measure_live_spectrogram_info)) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    info->rows = kRows;
    info->columns = kColumns;
    info->reserved = 0;
    info->fft_size = s->fftSize;
    info->hop = s->hop;
    info->min_hz = N60_MEASURE_LIVE_SPECTROGRAM_MIN_HZ;
    info->max_hz = s->maxHz;
    info->bin_hz = s->sampleRate / static_cast<double>(s->fftSize);
    return N60_MEASURE_OK;
}

int32_t n60_measure_live_spectrogram_push_stereo(n60_measure_live_spectrogram *s, const float *left, uint64_t left_stride,
                                            const float *right, uint64_t right_stride, uint64_t frames) {
    if (frames == 0) return N60_MEASURE_OK;
    if (s == nullptr || left == nullptr || right == nullptr || left_stride == 0 || right_stride == 0) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    s->pushStereo(left, left_stride, right, right_stride, frames);
    return N60_MEASURE_OK;
}

uint64_t n60_measure_live_spectrogram_total_columns(const n60_measure_live_spectrogram *s) {
    return s == nullptr ? 0 : s->totalColumns;
}

const uint8_t *n60_measure_live_spectrogram_image(const n60_measure_live_spectrogram *s) {
    return s == nullptr ? nullptr : s->image.data();
}

uint64_t n60_measure_live_spectrogram_column_end_sample(uint64_t index, uint64_t fft_size, uint64_t hop) {
    if (hop == 0) return 0;
    return ((fft_size + hop - 1) / hop + index) * hop;
}

double n60_measure_live_spectrogram_row_centre_hz(double min_hz, double max_hz, uint32_t rows, uint32_t row) {
    if (rows < 2) return min_hz;
    return min_hz * std::pow(max_hz / min_hz, static_cast<double>(row) / static_cast<double>(rows - 1));
}

int32_t n60_measure_live_spectrogram_row_for_hz(double min_hz, double max_hz, uint32_t rows, double hz) {
    if (!(hz >= min_hz) || !(hz <= max_hz) || rows < 2 || !(min_hz > 0) || !(max_hz > min_hz)) return -1;
    const double t = std::log(hz / min_hz) / std::log(max_hz / min_hz);
    const double row = std::round(t * static_cast<double>(rows - 1));
    return static_cast<int32_t>(std::min(std::max(row, 0.0), static_cast<double>(rows - 1)));
}

void n60_measure_live_spectrogram_colour_map(uint8_t *rgb_out) {
    if (rgb_out == nullptr) return;
    static constexpr double anchors[9][3] = {
        {68, 1, 84},     {71, 44, 122},  {59, 81, 139},  {44, 113, 142}, {33, 144, 141},
        {39, 173, 129},  {92, 200, 99},  {170, 220, 50}, {253, 231, 37},
    };
    for (int i = 0; i < 256; ++i) {
        const double position = static_cast<double>(i) / 255.0 * 8.0;
        const int k = std::min(static_cast<int>(position), 7);
        const double f = position - k;
        for (int c = 0; c < 3; ++c) {
            const double v = anchors[k][c] + (anchors[k + 1][c] - anchors[k][c]) * f;
            rgb_out[i * 3 + c] = static_cast<uint8_t>(std::round(v));
        }
    }
}

int32_t n60_measure_live_spectrogram_rgba(const uint8_t *image, uint32_t rows, uint32_t columns, uint64_t total_columns,
                                     uint8_t *rgba_out) {
    if (image == nullptr || rgba_out == nullptr || rows == 0 || columns == 0) return N60_MEASURE_ERR_ARGUMENT;
    uint8_t lut[768];
    n60_measure_live_spectrogram_colour_map(lut);
    const bool wrapped = total_columns >= columns;
    const uint64_t oldest = wrapped ? total_columns % columns : 0;
    for (uint32_t x = 0; x < columns; ++x) {
        const uint8_t *source = image + ((oldest + x) % columns) * rows;
        const bool written = wrapped || x < total_columns;
        for (uint32_t r = 0; r < rows; ++r) {
            const int level = written ? source[r] : 0;
            uint8_t *o = rgba_out + (static_cast<size_t>(rows - 1 - r) * columns + x) * 4;
            o[0] = lut[level * 3];
            o[1] = lut[level * 3 + 1];
            o[2] = lut[level * 3 + 2];
            o[3] = 255;
        }
    }
    return N60_MEASURE_OK;
}

}  // extern "C"

// MARK: - Bit activity

namespace {

struct BitChannel {
    uint32_t seenOne = 0;
    uint32_t seenZero = 0;
    uint64_t count = 0;
    std::vector<int32_t> recent;
    std::vector<int32_t> diffs;
    uint32_t recentWrite = 0;
    uint32_t recentCount = 0;

    void clear() {
        seenOne = 0;
        seenZero = 0;
        count = 0;
        recentWrite = 0;
        recentCount = 0;
    }

    void push(int32_t q) {
        const uint32_t v = static_cast<uint32_t>(q) & 0xFFFFFFu;
        seenOne |= v;
        seenZero |= ~v & 0xFFFFFFu;
        ++count;
        recent[recentWrite] = q;
        if (++recentWrite == kWindow) recentWrite = 0;
        if (recentCount < kWindow) ++recentCount;
    }

    // The lattice step in 24-bit LSBs (header note); 0 when there is none.
    double latticeStep() {
        const uint32_t n = recentCount;
        if (n <= 512) return 0;
        const uint32_t start = n == kWindow ? recentWrite : 0;
        size_t used = 0;
        int32_t previous = recent[start];
        for (uint32_t i = 1; i < n; ++i) {
            const int32_t x = recent[(start + i) % kWindow];
            const int32_t d = std::abs(x - previous);
            if (d != 0) diffs[used++] = d;
            previous = x;
        }
        if (used <= 256) return 0;
        std::sort(diffs.begin(), diffs.begin() + static_cast<std::ptrdiff_t>(used));
        int32_t smallestGap = INT32_MAX;
        for (size_t i = 1; i < used; ++i) {
            const int32_t gap = diffs[i] - diffs[i - 1];
            if (gap > 6 && gap < smallestGap) smallestGap = gap;
        }
        if (smallestGap == INT32_MAX) return 0;
        double step = smallestGap;
        if (step < 8) return 0;
        static constexpr double caps[5] = {4.0, 16.0, 64.0, 256.0, HUGE_VAL};
        for (double cap : caps) {
            double num = 0, den = 0;
            for (size_t i = 0; i < used; ++i) {
                const double d = diffs[i];
                const double multiple = std::fmax(std::round(d / step), 1.0);
                if (multiple > cap) break;
                num += d * multiple;
                den += multiple * multiple;
            }
            if (den > 0) step = num / den;
        }
        for (size_t i = 0; i < used; ++i) {
            const double d = diffs[i];
            const double multiple = std::fmax(std::round(d / step), 1.0);
            if (std::fabs(d - multiple * step) > 3.0) return 0;
        }
        return step;
    }
};

}  // namespace

struct n60_measure_bit_activity {
    std::vector<BitChannel> channels;
};

extern "C" {

int32_t n60_measure_bit_fixed_point(float x) {
    if (std::isnan(x)) return 0;  // G110: NaN reads as silence, not as the clamped negative full scale
    const double scaled = std::round(static_cast<double>(x) * 8388608.0);
    return static_cast<int32_t>(std::fmin(std::fmax(scaled, -8388608.0), 8388607.0));
}

int32_t n60_measure_bit_activity_create(uint32_t channels, n60_measure_bit_activity **out) {
    if (out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    *out = nullptr;
    if (channels == 0 || channels > N60_MEASURE_BIT_ACTIVITY_MAX_CHANNELS) return N60_MEASURE_ERR_ARGUMENT;
    auto *m = new (std::nothrow) n60_measure_bit_activity;
    if (m == nullptr) return N60_MEASURE_ERR_ALLOC;
    m->channels.resize(channels);
    for (auto &c : m->channels) {
        c.recent.assign(kWindow, 0);
        c.diffs.assign(kWindow, 0);
    }
    *out = m;
    return N60_MEASURE_OK;
}

void n60_measure_bit_activity_destroy(n60_measure_bit_activity *meter) { delete meter; }

void n60_measure_bit_activity_reset(n60_measure_bit_activity *meter) {
    if (meter == nullptr) return;
    for (auto &c : meter->channels) c.clear();
}

uint32_t n60_measure_bit_activity_channels(const n60_measure_bit_activity *meter) {
    return meter == nullptr ? 0 : static_cast<uint32_t>(meter->channels.size());
}

int32_t n60_measure_bit_activity_push(n60_measure_bit_activity *meter, uint32_t channel, const float *x, uint64_t stride,
                                      uint64_t count) {
    if (count == 0) return N60_MEASURE_OK;
    if (meter == nullptr || x == nullptr || stride == 0 || channel >= meter->channels.size()) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    BitChannel &c = meter->channels[channel];
    for (uint64_t i = 0; i < count; ++i) c.push(n60_measure_bit_fixed_point(x[i * stride]));
    return N60_MEASURE_OK;
}

int32_t n60_measure_bit_activity_readout(n60_measure_bit_activity *meter, uint32_t channel,
                                         n60_measure_bit_activity_channel *out) {
    if (meter == nullptr || out == nullptr || out->struct_size < sizeof(n60_measure_bit_activity_channel) ||
        channel >= meter->channels.size()) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    BitChannel &c = meter->channels[channel];
    out->samples = c.count;
    out->toggled_mask = c.seenOne & c.seenZero;
    out->depth_bits = 0;
    out->verdict = N60_MEASURE_BIT_VERDICT_SILENT;
    out->verdict_bits = 0;
    out->has_scaled_step = 0;
    out->scaled_step_lsb = 0;
    if (c.seenOne == 0) return N60_MEASURE_OK;
    out->depth_bits = std::max(24 - std::countr_zero(c.seenOne), 1);
    out->verdict = N60_MEASURE_BIT_VERDICT_EXACT;
    out->verdict_bits = out->depth_bits;
    if ((c.seenOne & 1u) != 0) {
        const double step = c.latticeStep();
        if (step > 0) {
            out->has_scaled_step = 1;
            out->scaled_step_lsb = step;
            out->verdict = N60_MEASURE_BIT_VERDICT_SCALED;
            const long bits = std::lround(24 - std::log2(std::fmax(step, 1.0)));
            out->verdict_bits = static_cast<int32_t>(std::max(bits, 1L));
        }
    }
    return N60_MEASURE_OK;
}

// MARK: - Sample rings

uint64_t n60_measure_ring_append(float *ring, uint64_t capacity, uint64_t write, const float *source, uint64_t frames) {
    if (ring == nullptr || capacity == 0) return 0;
    if (source == nullptr || frames == 0) return write % capacity;
    const uint64_t kept = std::min(frames, capacity);
    const uint64_t skip = frames - kept;
    const uint64_t begin = (write + skip) % capacity;
    const uint64_t first = std::min(kept, capacity - begin);
    std::copy(source + skip, source + skip + first, ring + begin);
    if (first < kept) std::copy(source + skip + first, source + skip + kept, ring);
    return (write + frames) % capacity;
}

void n60_measure_ring_copy(const float *ring, uint64_t capacity, uint64_t start, uint64_t count, float *out) {
    if (ring == nullptr || out == nullptr || capacity == 0) return;
    start %= capacity;
    count = std::min(count, capacity);
    const uint64_t first = std::min(count, capacity - start);
    std::copy(ring + start, ring + start + first, out);
    if (first < count) std::copy(ring, ring + (count - first), out + first);
}

uint64_t n60_measure_ring_latest_start(uint64_t capacity, uint64_t write, uint64_t count) {
    if (capacity == 0) return 0;
    count = std::min(count, capacity);
    return (write % capacity + capacity - count) % capacity;
}

uint64_t n60_measure_ring_decimate_pair(const float *ring_a, const float *ring_b, uint64_t capacity, uint64_t write,
                                        uint64_t filled, uint64_t history, uint64_t limit, float *out_a, float *out_b) {
    if (ring_a == nullptr || ring_b == nullptr || out_a == nullptr || out_b == nullptr || capacity == 0) return 0;
    const uint64_t usable = std::min(std::min(filled, history), capacity);
    const uint64_t points = std::min(usable, limit);
    if (points == 0) return 0;
    const uint64_t step = std::max<uint64_t>(usable / points, 1);
    const uint64_t start = n60_measure_ring_latest_start(capacity, write, usable);
    uint64_t written = 0;
    for (uint64_t offset = 0; offset < usable && written < points; offset += step) {
        const uint64_t s = (start + offset) % capacity;
        out_a[written] = ring_a[s];
        out_b[written] = ring_b[s];
        ++written;
    }
    return written;
}

void n60_measure_deinterleave(const float *interleaved, uint32_t stride, uint32_t channel, uint64_t frames, float *out) {
    if (interleaved == nullptr || out == nullptr || channel >= stride) return;
    for (uint64_t n = 0; n < frames; ++n) out[n] = interleaved[n * stride + channel];
}

}  // extern "C"
