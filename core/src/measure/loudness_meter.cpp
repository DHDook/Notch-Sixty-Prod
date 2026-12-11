// Programme loudness meter (E21 S15 part 3b, gap G96; measure ABI v14), moved from the shell's UI/LoudnessMeter.swift.
// Part 3c (G103): fixed history rings, run-based processing, an immediate trim when the history limit drops, histogram
// sums rebuilt once per ring turnover, and EBU Tech 3341/3342 conformance cases in the harness.
//
// Public sources: ITU-R BS.1770-4 (K-weighting, Table 3 channel weights, gating), EBU Tech 3341 (momentary,
// short-term and integrated loudness; -70 LUFS absolute and -10 LU relative gates) and EBU Tech 3342 (loudness range;
// -70 LUFS and -20 LU gates, 10th to 95th percentile). The per-readout integrated and range values come from fixed
// 0.01 dB histograms (E32 S3, R18), within one bin of the exact values; the exact gates stay for tests.
//
// Threading and memory: worker thread only (the analysis queue), never the audio callback. create allocates
// everything (nothrow; ERR_ALLOC on failure): the two histograms (about 480 KB) and two history rings of
// N60_MEASURE_LOUDNESS_MAX_HISTORY doubles (about 6.9 MB each, left uninitialised so pages are touched only as blocks
// arrive). process, append and set_history_limit never allocate. A histogram rebuild walks its ring (linear in the
// history limit): each ring rebuilds once per turnover, and the two rings are staggered by about half a ring, so at
// large limits their rebuilds (about 10 ms each at the 24 h limit, once a day) fall about half a turnover apart. A
// lowered limit rebuilds both in that call. The first exact read allocates one scratch array the
// size of a ring (ERR_ALLOC if that fails) and reuses it. No locks; deterministic (fixed summation order, no threads):
// each channel's squared K-weighted samples are summed in sample order within a 100 ms sub-block and the channels are
// combined in channel order when it completes, so the readout does not depend on how the input is chunked.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <new>

#include "kweighting.hpp"
#include "n60/measure.h"

namespace {

using n60::measure_detail::KWeighting;

constexpr double kNaN = std::numeric_limits<double>::quiet_NaN();
constexpr int kMomentary = 4;
constexpr int kShortTerm = 30;
constexpr uint32_t kMaxChannels = N60_MEASURE_LOUDNESS_MAX_CHANNELS;

inline double loudnessOf(double power) { return N60_MEASURE_LOUDNESS_OFFSET_LU + 10 * std::log10(power); }
inline double powerOf(double lufs) { return std::pow(10.0, (lufs - N60_MEASURE_LOUDNESS_OFFSET_LU) / 10); }

// Absolute-gated values in 0.01 dB bins from -70 to +30 LUFS: count, power sum (for the gated mean) and loudness sum
// (a percentile reads the bin mean). Values enter and leave (the history trim) symmetrically; the sums are rebuilt
// from the history once per turnover so add-and-subtract rounding cannot build up over days.
struct Histogram {
    static constexpr double kBinWidth = 0.01;
    static constexpr double kLowest = N60_MEASURE_LOUDNESS_ABSOLUTE_GATE_LUFS;
    static constexpr int kBins = 10000;  // (30 - kLowest) / kBinWidth
    int64_t *counts = nullptr;
    double *powerSums = nullptr;
    double *loudnessSums = nullptr;
    int64_t total = 0;
    double totalPower = 0;
    double gatePower = powerOf(kLowest);

    Histogram() = default;
    Histogram(const Histogram &) = delete;
    Histogram &operator=(const Histogram &) = delete;
    ~Histogram() {
        delete[] counts;
        delete[] powerSums;
        delete[] loudnessSums;
    }
    bool allocate() {
        counts = new (std::nothrow) int64_t[kBins]();
        powerSums = new (std::nothrow) double[kBins]();
        loudnessSums = new (std::nothrow) double[kBins]();
        return counts != nullptr && powerSums != nullptr && loudnessSums != nullptr;
    }

    static int bin(double l) {
        const double b = std::floor((l - kLowest) / kBinWidth);
        if (!(b > 0)) return 0;
        return b >= kBins - 1 ? kBins - 1 : static_cast<int>(b);
    }
    void update(double power, int sign) {
        if (!(power >= gatePower)) return;
        const double l = loudnessOf(power);
        const int b = bin(l);
        counts[b] += sign;
        powerSums[b] += sign * power;
        loudnessSums[b] += sign * l;
        total += sign;
        totalPower += sign * power;
        if (counts[b] <= 0) { counts[b] = 0; powerSums[b] = 0; loudnessSums[b] = 0; }
        if (total <= 0) { total = 0; totalPower = 0; }
    }
    void clear() {
        std::fill(counts, counts + kBins, int64_t{0});
        std::fill(powerSums, powerSums + kBins, 0.0);
        std::fill(loudnessSums, loudnessSums + kBins, 0.0);
        total = 0;
        totalPower = 0;
    }
    // The first bin above a gate: the gate's own bin counts when its mean is above the gate.
    int firstKept(double gate) const {
        const int g = bin(gate);
        if (counts[g] > 0 && loudnessSums[g] / counts[g] > gate) return g;
        return g + 1;
    }
    double integrated() const {
        if (total <= 0) return kNaN;
        const double gate = loudnessOf(totalPower / total) + N60_MEASURE_LOUDNESS_INTEGRATED_GATE_LU;
        int64_t count = 0;
        double power = 0;
        for (int b = firstKept(gate); b < kBins; ++b) {
            count += counts[b];
            power += powerSums[b];
        }
        return count > 0 ? loudnessOf(power / count) : kNaN;
    }
    double valueAtRank(int first, int64_t rank) const {
        int64_t seen = 0;
        for (int b = first; b < kBins; ++b) {
            if (counts[b] <= 0) continue;
            seen += counts[b];
            if (rank < seen) return loudnessSums[b] / counts[b];
        }
        return kLowest;
    }
    double range() const {
        if (total <= 0) return kNaN;
        const double gate = loudnessOf(totalPower / total) + N60_MEASURE_LOUDNESS_RANGE_GATE_LU;
        const int first = firstKept(gate);
        int64_t kept = 0;
        for (int b = first; b < kBins; ++b) kept += counts[b];
        if (kept < 2) return kept == 0 ? kNaN : 0;
        const auto percentile = [&](double p) {
            const double position = p * static_cast<double>(kept - 1);
            const int64_t lower = static_cast<int64_t>(std::floor(position));
            const int64_t upper = std::min(lower + 1, kept - 1);
            const double low = valueAtRank(first, lower);
            return low + (valueAtRank(first, upper) - low) * (position - static_cast<double>(lower));
        };
        return percentile(0.95) - percentile(0.10);
    }
};

// A fixed ring holding the most recent `limit` values (limit <= capacity), oldest first, with its histogram.
struct History {
    double *values = nullptr;  // capacity entries, uninitialised until written
    uint32_t capacity = 0;
    uint32_t start = 0;
    uint32_t count = 0;
    uint32_t evictedSinceRebuild = 0;
    // A staggered ring makes its first rebuild after a cleared or trimmed start half a ring early, so the block and
    // short-term rings (which evict nearly in step) rebuild about half a turnover apart at large limits.
    bool staggered = false;
    bool firstCycle = true;
    Histogram histogram;

    History() = default;
    History(const History &) = delete;
    History &operator=(const History &) = delete;
    ~History() { delete[] values; }
    bool allocate(uint32_t size) {
        values = new (std::nothrow) double[size];
        capacity = values != nullptr ? size : 0;
        return values != nullptr && histogram.allocate();
    }

    double at(uint32_t i) const {
        const uint64_t j = static_cast<uint64_t>(start) + i;
        return values[j >= capacity ? j - capacity : j];
    }
    void dropOldest() {
        histogram.update(values[start], -1);
        start = start + 1 == capacity ? 0 : start + 1;
        --count;
        ++evictedSinceRebuild;
    }
    // The histogram again from the values held (sums without add-and-subtract history).
    void rebuild() {
        histogram.clear();
        for (uint32_t i = 0; i < count; ++i) histogram.update(at(i), 1);
        evictedSinceRebuild = 0;
    }
    void append(double value, uint32_t limit) {
        while (count >= limit && count > 0) dropOldest();
        const uint64_t j = static_cast<uint64_t>(start) + count;
        values[j >= capacity ? j - capacity : j] = value;
        ++count;
        histogram.update(value, 1);
        const uint32_t due = staggered && firstCycle ? std::max<uint32_t>(1, limit / 2) : limit;
        if (evictedSinceRebuild >= due) {
            rebuild();
            firstCycle = false;
        }
    }
    // Keeps the newest `limit` values at once (a lowered limit), then rebuilds the histogram.
    void trimTo(uint32_t limit) {
        if (count <= limit) return;
        while (count > limit) dropOldest();
        rebuild();
        firstCycle = true;
    }
    void clear() {
        start = 0;
        count = 0;
        evictedSinceRebuild = 0;
        firstCycle = true;
        histogram.clear();
    }
};

// Tech 3341 integrated loudness over `count` powers read through `at` (oldest first).
template <typename At>
double exactIntegrated(uint64_t count, At at) {
    const double absoluteGate = powerOf(N60_MEASURE_LOUDNESS_ABSOLUTE_GATE_LUFS);
    double total = 0;
    uint64_t n = 0;
    for (uint64_t i = 0; i < count; ++i)
        if (at(i) >= absoluteGate) { total += at(i); ++n; }
    if (n == 0) return kNaN;
    const double relativeGate = powerOf(loudnessOf(total / static_cast<double>(n)) + N60_MEASURE_LOUDNESS_INTEGRATED_GATE_LU);
    double gated = 0;
    uint64_t gatedCount = 0;
    for (uint64_t i = 0; i < count; ++i)
        if (at(i) >= absoluteGate && at(i) > relativeGate) { gated += at(i); ++gatedCount; }
    return gatedCount > 0 ? loudnessOf(gated / static_cast<double>(gatedCount)) : kNaN;
}

// Tech 3342 loudness range over `count` powers read through `at`; `scratch` holds at least `count` doubles. The four
// order statistics are found by selection (the same values a full sort gives).
template <typename At>
double exactRange(uint64_t count, At at, double *scratch) {
    const double absoluteGate = powerOf(N60_MEASURE_LOUDNESS_ABSOLUTE_GATE_LUFS);
    double total = 0;
    uint64_t n = 0;
    for (uint64_t i = 0; i < count; ++i)
        if (at(i) >= absoluteGate) { total += at(i); ++n; }
    if (n == 0) return kNaN;
    const double relativeGate = powerOf(loudnessOf(total / static_cast<double>(n)) + N60_MEASURE_LOUDNESS_RANGE_GATE_LU);
    uint64_t kept = 0;
    for (uint64_t i = 0; i < count; ++i)
        if (at(i) >= absoluteGate && at(i) > relativeGate) scratch[kept++] = loudnessOf(at(i));
    if (kept < 2) return kept == 0 ? kNaN : 0;
    const auto rankValue = [&](uint64_t rank) {
        std::nth_element(scratch, scratch + rank, scratch + kept);
        return scratch[rank];
    };
    const auto percentile = [&](double p) {
        const double position = p * static_cast<double>(kept - 1);
        const uint64_t lower = static_cast<uint64_t>(std::floor(position));
        const uint64_t upper = std::min(lower + 1, kept - 1);
        const double low = rankValue(lower);
        return low + (rankValue(upper) - low) * (position - static_cast<double>(lower));
    };
    return percentile(0.95) - percentile(0.10);
}

}  // namespace

struct n60_measure_loudness_meter {
    double rate = 0;
    uint32_t channels = 0;
    uint32_t subBlockFrames = 1;
    KWeighting filters[kMaxChannels];
    double weights[kMaxChannels] = {};
    double channelSums[kMaxChannels] = {};  // this sub-block's squared K-weighted samples, per channel
    uint32_t fill = 0;
    double ring[kShortTerm] = {};
    int ringIndex = 0;
    int ringCount = 0;
    History blocks, shortTerms;
    double *scratch = nullptr;  // exact reads only; N60_MEASURE_LOUDNESS_MAX_HISTORY doubles once allocated
    double momentaryMax = 0, shortTermMax = 0;
    bool gapped = false;
    double momentary = kNaN, shortTerm = kNaN;
    double cachedIntegrated = kNaN, cachedRange = kNaN;
    int64_t cachedAt = -1;
    int64_t blocksAppended = 0;  // never drops at the trim, so the readout keeps refreshing after it
    uint32_t historyLimit = N60_MEASURE_LOUDNESS_MAX_HISTORY;

    n60_measure_loudness_meter() = default;
    n60_measure_loudness_meter(const n60_measure_loudness_meter &) = delete;
    n60_measure_loudness_meter &operator=(const n60_measure_loudness_meter &) = delete;
    ~n60_measure_loudness_meter() { delete[] scratch; }

    double meanOfLatest(int count) const {
        double total = 0;
        for (int offset = 1; offset <= count; ++offset) total += ring[(ringIndex - offset + kShortTerm) % kShortTerm];
        return total / count;
    }
    void completeSubBlock() {
        double sum = 0;
        for (uint32_t c = 0; c < channels; ++c) {
            if (weights[c] > 0) sum += weights[c] * channelSums[c];
            channelSums[c] = 0;
        }
        const double value = sum / subBlockFrames;
        fill = 0;
        ring[ringIndex] = value;
        ringIndex = (ringIndex + 1) % kShortTerm;
        ringCount = std::min(ringCount + 1, kShortTerm);
        if (ringCount >= kMomentary) {
            const double power = meanOfLatest(kMomentary);
            momentary = power;
            momentaryMax = std::max(momentaryMax, power);
            blocks.append(power, historyLimit);
            ++blocksAppended;
        }
        if (ringCount >= kShortTerm) {
            const double power = meanOfLatest(kShortTerm);
            shortTerm = power;
            shortTermMax = std::max(shortTermMax, power);
            shortTerms.append(power, historyLimit);
        }
    }
    // Frames [offset, offset + frames): planar (channel c at planes[c][n]) or interleaved (frames[n * stride + c]),
    // in runs up to the next sub-block edge; each channel's filter runs over the whole run.
    void process(const float *const *planes, const float *interleaved, uint32_t stride, uint64_t frames) {
        uint64_t n = 0;
        while (n < frames) {
            const uint64_t room = subBlockFrames - fill;
            const uint64_t run = frames - n < room ? frames - n : room;
            for (uint32_t c = 0; c < channels; ++c) {
                if (!(weights[c] > 0)) continue;
                KWeighting &filter = filters[c];
                double acc = channelSums[c];
                if (planes != nullptr) {
                    const float *x = planes[c] + n;
                    for (uint64_t i = 0; i < run; ++i) {
                        const double y = filter.process(x[i]);
                        acc += y * y;
                    }
                } else {
                    const float *x = interleaved + n * stride + c;
                    for (uint64_t i = 0; i < run; ++i) {
                        const double y = filter.process(x[i * stride]);
                        acc += y * y;
                    }
                }
                channelSums[c] = acc;
            }
            fill += static_cast<uint32_t>(run);
            n += run;
            if (fill == subBlockFrames) completeSubBlock();
        }
    }
    void markDiscontinuity(bool lost) {
        for (uint32_t c = 0; c < channels; ++c) {
            filters[c].reset();
            channelSums[c] = 0;
        }
        fill = 0;
        ringIndex = 0;
        ringCount = 0;
        momentary = kNaN;
        shortTerm = kNaN;
        if (lost) gapped = true;
    }
    void reset() {
        markDiscontinuity(false);
        blocks.clear();
        shortTerms.clear();
        momentaryMax = 0;
        shortTermMax = 0;
        gapped = false;
        cachedIntegrated = kNaN;
        cachedRange = kNaN;
        cachedAt = -1;
        blocksAppended = 0;
    }
};

extern "C" {

double n60_measure_loudness_channel_weight(double azimuthDegrees, double elevationDegrees, int32_t isLfe) {
    if (isLfe != 0) return 0;
    if (std::fabs(elevationDegrees) >= 30) return 1;
    return std::fabs(azimuthDegrees) > 60 ? N60_MEASURE_LOUDNESS_SURROUND_WEIGHT : 1;
}

double n60_measure_loudness_from_power(double power) { return loudnessOf(power); }
double n60_measure_loudness_to_power(double lufs) { return powerOf(lufs); }

int32_t n60_measure_kweighting_design(double sampleRate, double *shelf5, double *highPass5) {
    if (shelf5 == nullptr || highPass5 == nullptr || !std::isfinite(sampleRate) || !(sampleRate > 0))
        return N60_MEASURE_ERR_ARGUMENT;
    const KWeighting k(sampleRate);
    const double s[5] = {k.shelf.b0, k.shelf.b1, k.shelf.b2, k.shelf.a1, k.shelf.a2};
    const double h[5] = {k.hp.b0, k.hp.b1, k.hp.b2, k.hp.a1, k.hp.a2};
    for (int i = 0; i < 5; ++i) {
        shelf5[i] = s[i];
        highPass5[i] = h[i];
    }
    return N60_MEASURE_OK;
}

int32_t n60_measure_loudness_create(double sampleRate, const double *weights, uint32_t channelCount,
                                    n60_measure_loudness_meter **meterOut) {
    if (meterOut == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    *meterOut = nullptr;
    if (!std::isfinite(sampleRate) || !(sampleRate > 0) || sampleRate > 768000.0 ||
        channelCount > N60_MEASURE_LOUDNESS_MAX_CHANNELS || (channelCount > 0 && weights == nullptr))
        return N60_MEASURE_ERR_ARGUMENT;
    for (uint32_t c = 0; c < channelCount; ++c)
        if (!std::isfinite(weights[c]) || weights[c] < 0) return N60_MEASURE_ERR_ARGUMENT;
    auto *meter = new (std::nothrow) n60_measure_loudness_meter();
    if (meter == nullptr) return N60_MEASURE_ERR_ALLOC;
    meter->shortTerms.staggered = true;
    if (!meter->blocks.allocate(N60_MEASURE_LOUDNESS_MAX_HISTORY) ||
        !meter->shortTerms.allocate(N60_MEASURE_LOUDNESS_MAX_HISTORY)) {
        delete meter;
        return N60_MEASURE_ERR_ALLOC;
    }
    meter->rate = sampleRate;
    meter->channels = channelCount;
    const double frames = std::round(sampleRate * 0.1);
    meter->subBlockFrames = frames < 1 ? 1u : static_cast<uint32_t>(frames);
    const KWeighting design(sampleRate);
    for (uint32_t c = 0; c < channelCount; ++c) {
        meter->filters[c] = design;
        meter->weights[c] = weights[c];
    }
    *meterOut = meter;
    return N60_MEASURE_OK;
}

void n60_measure_loudness_destroy(n60_measure_loudness_meter *meter) { delete meter; }

uint32_t n60_measure_loudness_sub_block_frames(const n60_measure_loudness_meter *meter) {
    return meter != nullptr ? meter->subBlockFrames : 0;
}

void n60_measure_loudness_set_history_limit(n60_measure_loudness_meter *meter, uint32_t limit) {
    if (meter == nullptr) return;
    const uint32_t clamped = std::clamp(limit, 1u, N60_MEASURE_LOUDNESS_MAX_HISTORY);
    if (clamped == meter->historyLimit) return;
    meter->historyLimit = clamped;
    meter->blocks.trimTo(clamped);
    meter->shortTerms.trimTo(clamped);
    meter->cachedAt = -1;  // the next read refreshes from the trimmed histograms
}

uint32_t n60_measure_loudness_history_limit(const n60_measure_loudness_meter *meter) {
    return meter != nullptr ? meter->historyLimit : 0;
}

int32_t n60_measure_loudness_process_planar(n60_measure_loudness_meter *meter, const float *const *channels,
                                            uint32_t channelCount, uint64_t frames) {
    if (meter == nullptr || channelCount != meter->channels || (channelCount > 0 && frames > 0 && channels == nullptr))
        return N60_MEASURE_ERR_ARGUMENT;
    if (channelCount == 0) return N60_MEASURE_OK;
    for (uint32_t c = 0; c < channelCount; ++c)
        if (frames > 0 && channels[c] == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    meter->process(channels, nullptr, 0, frames);
    return N60_MEASURE_OK;
}

int32_t n60_measure_loudness_process_interleaved(n60_measure_loudness_meter *meter, const float *frames,
                                                 uint32_t frameStride, uint64_t frameCount) {
    if (meter == nullptr || frameStride < meter->channels || (frameCount > 0 && meter->channels > 0 && frames == nullptr))
        return N60_MEASURE_ERR_ARGUMENT;
    if (meter->channels == 0) return N60_MEASURE_OK;
    meter->process(nullptr, frames, frameStride, frameCount);
    return N60_MEASURE_OK;
}

void n60_measure_loudness_mark_discontinuity(n60_measure_loudness_meter *meter, int32_t framesLost) {
    if (meter != nullptr) meter->markDiscontinuity(framesLost != 0);
}

void n60_measure_loudness_reset(n60_measure_loudness_meter *meter) {
    if (meter != nullptr) meter->reset();
}

int32_t n60_measure_loudness_append_synthetic(n60_measure_loudness_meter *meter, double blockPower,
                                              double shortTermPower) {
    if (meter == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    meter->blocks.append(blockPower, meter->historyLimit);
    meter->shortTerms.append(shortTermPower, meter->historyLimit);
    ++meter->blocksAppended;
    return N60_MEASURE_OK;
}

int32_t n60_measure_loudness_read(n60_measure_loudness_meter *meter, int32_t exact,
                                  n60_measure_loudness_readout *readout) {
    if (meter == nullptr || readout == nullptr || readout->structSize < sizeof(n60_measure_loudness_readout))
        return N60_MEASURE_ERR_ARGUMENT;
    if (exact != 0) {
        if (meter->scratch == nullptr) {
            meter->scratch = new (std::nothrow) double[N60_MEASURE_LOUDNESS_MAX_HISTORY];
            if (meter->scratch == nullptr) return N60_MEASURE_ERR_ALLOC;
        }
        const History &b = meter->blocks, &st = meter->shortTerms;
        meter->cachedIntegrated = exactIntegrated(b.count, [&b](uint64_t i) { return b.at(static_cast<uint32_t>(i)); });
        meter->cachedRange =
            exactRange(st.count, [&st](uint64_t i) { return st.at(static_cast<uint32_t>(i)); }, meter->scratch);
        meter->cachedAt = meter->blocksAppended;
    } else if (meter->cachedAt < 0 || meter->blocksAppended - meter->cachedAt >= N60_MEASURE_LOUDNESS_REFRESH_BLOCKS) {
        meter->cachedIntegrated = meter->blocks.histogram.integrated();
        meter->cachedRange = meter->shortTerms.histogram.range();
        meter->cachedAt = meter->blocksAppended;
    }
    const auto lufs = [](double power) { return power > 0 ? loudnessOf(power) : kNaN; };
    readout->gapped = meter->gapped ? 1u : 0u;
    readout->momentary = lufs(meter->momentary);
    readout->shortTerm = lufs(meter->shortTerm);
    readout->integrated = meter->cachedIntegrated;
    readout->range = meter->cachedRange;
    readout->momentaryMax = lufs(meter->momentaryMax);
    readout->shortTermMax = lufs(meter->shortTermMax);
    const uint32_t blocks = meter->blocks.count;
    readout->measuredSeconds = static_cast<double>(blocks > 0 ? blocks + 3u : 0u) * 0.1;
    return N60_MEASURE_OK;
}

double n60_measure_loudness_integrated(const double *blockPowers, uint64_t count) {
    if (count > 0 && blockPowers == nullptr) return kNaN;
    return exactIntegrated(count, [blockPowers](uint64_t i) { return blockPowers[i]; });
}

double n60_measure_loudness_range(const double *shortTermPowers, uint64_t count) {
    if (count > 0 && shortTermPowers == nullptr) return kNaN;
    // Off the meter: a plain array of any length, so the scratch is allocated here (nothrow; NaN if it cannot be).
    double *scratch = new (std::nothrow) double[count > 0 ? count : 1];
    if (scratch == nullptr) return kNaN;
    const double value = exactRange(count, [shortTermPowers](uint64_t i) { return shortTermPowers[i]; }, scratch);
    delete[] scratch;
    return value;
}

}  // extern "C"
