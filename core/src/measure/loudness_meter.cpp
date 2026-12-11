// Programme loudness meter (E21 S15 part 3b, gap G96; measure ABI v14), moved from the shell's UI/LoudnessMeter.swift.
//
// Public sources: ITU-R BS.1770-4 (K-weighting, Table 3 channel weights, gating), EBU Tech 3341 (momentary,
// short-term and integrated loudness; -70 LUFS absolute and -10 LU relative gates) and EBU Tech 3342 (loudness range;
// -70 LUFS and -20 LU gates, 10th to 95th percentile). The per-readout integrated and range values come from fixed
// 0.01 dB histograms (E32 S3, R18), within one bin of the exact sort; the exact sort stays for tests.
//
// Threading and memory: worker thread only (the analysis queue), never the audio callback. create allocates the
// filters and the two histograms (about 480 KB); the two histories grow by std::vector as blocks arrive (up to the
// history limit plus 1,000 entries, 24 h by default: about 14 MB each), and an exact read copies one history to sort
// it. Under -fno-exceptions an out-of-memory ends the process, as the other offline measurement maths. No locks;
// deterministic (fixed summation order, no threads).
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <new>
#include <vector>

#include "kweighting.hpp"
#include "n60/measure.h"

namespace {

using n60::measure_detail::KWeighting;

constexpr double kNaN = std::numeric_limits<double>::quiet_NaN();
constexpr int kMomentary = 4;
constexpr int kShortTerm = 30;
constexpr uint32_t kTrimChunk = 1000;

inline double loudnessOf(double power) { return N60_MEASURE_LOUDNESS_OFFSET_LU + 10 * std::log10(power); }
inline double powerOf(double lufs) { return std::pow(10.0, (lufs - N60_MEASURE_LOUDNESS_OFFSET_LU) / 10); }

// Absolute-gated values in 0.01 dB bins from -70 to +30 LUFS: count, power sum (for the gated mean) and loudness sum
// (a percentile reads the bin mean). Values enter and leave (the history trim) symmetrically.
struct Histogram {
    static constexpr double kBinWidth = 0.01;
    static constexpr double kLowest = N60_MEASURE_LOUDNESS_ABSOLUTE_GATE_LUFS;
    static constexpr int kBins = 10000;  // (30 - kLowest) / kBinWidth
    std::vector<int64_t> counts;
    std::vector<double> powerSums, loudnessSums;
    int64_t total = 0;
    double totalPower = 0;
    double gatePower;

    Histogram() : counts(kBins, 0), powerSums(kBins, 0), loudnessSums(kBins, 0), gatePower(powerOf(kLowest)) {}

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
        std::fill(counts.begin(), counts.end(), 0);
        std::fill(powerSums.begin(), powerSums.end(), 0.0);
        std::fill(loudnessSums.begin(), loudnessSums.end(), 0.0);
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

double exactIntegrated(const double *powers, uint64_t count) {
    const double absoluteGate = powerOf(N60_MEASURE_LOUDNESS_ABSOLUTE_GATE_LUFS);
    double total = 0;
    uint64_t n = 0;
    for (uint64_t i = 0; i < count; ++i)
        if (powers[i] >= absoluteGate) { total += powers[i]; ++n; }
    if (n == 0) return kNaN;
    const double relativeGate = powerOf(loudnessOf(total / static_cast<double>(n)) + N60_MEASURE_LOUDNESS_INTEGRATED_GATE_LU);
    double gated = 0;
    uint64_t gatedCount = 0;
    for (uint64_t i = 0; i < count; ++i)
        if (powers[i] >= absoluteGate && powers[i] > relativeGate) { gated += powers[i]; ++gatedCount; }
    return gatedCount > 0 ? loudnessOf(gated / static_cast<double>(gatedCount)) : kNaN;
}

double exactRange(const double *powers, uint64_t count) {
    const double absoluteGate = powerOf(N60_MEASURE_LOUDNESS_ABSOLUTE_GATE_LUFS);
    double total = 0;
    uint64_t n = 0;
    for (uint64_t i = 0; i < count; ++i)
        if (powers[i] >= absoluteGate) { total += powers[i]; ++n; }
    if (n == 0) return kNaN;
    const double relativeGate = powerOf(loudnessOf(total / static_cast<double>(n)) + N60_MEASURE_LOUDNESS_RANGE_GATE_LU);
    std::vector<double> kept;
    kept.reserve(static_cast<size_t>(n));
    for (uint64_t i = 0; i < count; ++i)
        if (powers[i] >= absoluteGate && powers[i] > relativeGate) kept.push_back(loudnessOf(powers[i]));
    if (kept.size() < 2) return kept.empty() ? kNaN : 0;
    std::sort(kept.begin(), kept.end());
    const auto percentile = [&](double p) {
        const double position = p * static_cast<double>(kept.size() - 1);
        const size_t lower = static_cast<size_t>(std::floor(position));
        const size_t upper = std::min(lower + 1, kept.size() - 1);
        return kept[lower] + (kept[upper] - kept[lower]) * (position - static_cast<double>(lower));
    };
    return percentile(0.95) - percentile(0.10);
}

}  // namespace

struct n60_measure_loudness_meter {
    double rate = 0;
    uint32_t channels = 0;
    uint32_t subBlockFrames = 1;
    std::vector<KWeighting> filters;
    std::vector<double> weights;
    uint32_t fill = 0;
    double sum = 0;
    double ring[kShortTerm] = {};
    int ringIndex = 0;
    int ringCount = 0;
    std::vector<double> blockPowers, shortTermPowers;
    Histogram blockHistogram, shortTermHistogram;
    double momentaryMax = 0, shortTermMax = 0;
    bool gapped = false;
    double momentary = kNaN, shortTerm = kNaN;
    double cachedIntegrated = kNaN, cachedRange = kNaN;
    int64_t cachedAt = -1;
    int64_t blocksAppended = 0;  // never drops at the trim, so the readout keeps refreshing after it
    uint32_t historyLimit = N60_MEASURE_LOUDNESS_MAX_HISTORY;

    double meanOfLatest(int count) const {
        double total = 0;
        for (int offset = 1; offset <= count; ++offset) total += ring[(ringIndex - offset + kShortTerm) % kShortTerm];
        return total / count;
    }
    void append(std::vector<double> &history, double value, Histogram &histogram) {
        history.push_back(value);
        histogram.update(value, 1);
        if (history.size() > static_cast<size_t>(historyLimit) + kTrimChunk) {
            for (uint32_t i = 0; i < kTrimChunk; ++i) histogram.update(history[i], -1);
            history.erase(history.begin(), history.begin() + kTrimChunk);
        }
    }
    void completeSubBlock() {
        const double value = sum / subBlockFrames;
        sum = 0;
        fill = 0;
        ring[ringIndex] = value;
        ringIndex = (ringIndex + 1) % kShortTerm;
        ringCount = std::min(ringCount + 1, kShortTerm);
        if (ringCount >= kMomentary) {
            const double power = meanOfLatest(kMomentary);
            momentary = power;
            momentaryMax = std::max(momentaryMax, power);
            append(blockPowers, power, blockHistogram);
            ++blocksAppended;
        }
        if (ringCount >= kShortTerm) {
            const double power = meanOfLatest(kShortTerm);
            shortTerm = power;
            shortTermMax = std::max(shortTermMax, power);
            append(shortTermPowers, power, shortTermHistogram);
        }
    }
    // One frame: channel c at frame[c * channelStride].
    inline void frame(const float *const *planes, const float *interleaved, uint64_t n, uint32_t stride) {
        double acc = 0;
        for (uint32_t c = 0; c < channels; ++c) {
            if (!(weights[c] > 0)) continue;
            const double x = planes != nullptr ? planes[c][n] : interleaved[n * stride + c];
            const double y = filters[c].process(x);
            acc += weights[c] * y * y;
        }
        sum += acc;
        if (++fill == subBlockFrames) completeSubBlock();
    }
    void markDiscontinuity(bool lost) {
        for (auto &f : filters) f.reset();
        fill = 0;
        sum = 0;
        ringIndex = 0;
        ringCount = 0;
        momentary = kNaN;
        shortTerm = kNaN;
        if (lost) gapped = true;
    }
    void reset() {
        markDiscontinuity(false);
        blockPowers.clear();
        shortTermPowers.clear();
        blockHistogram.clear();
        shortTermHistogram.clear();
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
    meter->rate = sampleRate;
    meter->channels = channelCount;
    const double frames = std::round(sampleRate * 0.1);
    meter->subBlockFrames = frames < 1 ? 1u : static_cast<uint32_t>(frames);
    meter->filters.assign(channelCount, KWeighting(sampleRate));
    meter->weights.assign(weights, weights + channelCount);
    *meterOut = meter;
    return N60_MEASURE_OK;
}

void n60_measure_loudness_destroy(n60_measure_loudness_meter *meter) { delete meter; }

uint32_t n60_measure_loudness_sub_block_frames(const n60_measure_loudness_meter *meter) {
    return meter != nullptr ? meter->subBlockFrames : 0;
}

void n60_measure_loudness_set_history_limit(n60_measure_loudness_meter *meter, uint32_t limit) {
    if (meter != nullptr) meter->historyLimit = limit;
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
    for (uint64_t n = 0; n < frames; ++n) meter->frame(channels, nullptr, n, 0);
    return N60_MEASURE_OK;
}

int32_t n60_measure_loudness_process_interleaved(n60_measure_loudness_meter *meter, const float *frames,
                                                 uint32_t frameStride, uint64_t frameCount) {
    if (meter == nullptr || frameStride < meter->channels || (frameCount > 0 && meter->channels > 0 && frames == nullptr))
        return N60_MEASURE_ERR_ARGUMENT;
    if (meter->channels == 0) return N60_MEASURE_OK;
    for (uint64_t n = 0; n < frameCount; ++n) meter->frame(nullptr, frames, n, frameStride);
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
    meter->append(meter->blockPowers, blockPower, meter->blockHistogram);
    meter->append(meter->shortTermPowers, shortTermPower, meter->shortTermHistogram);
    ++meter->blocksAppended;
    return N60_MEASURE_OK;
}

int32_t n60_measure_loudness_read(n60_measure_loudness_meter *meter, int32_t exact,
                                  n60_measure_loudness_readout *readout) {
    if (meter == nullptr || readout == nullptr || readout->structSize < sizeof(n60_measure_loudness_readout))
        return N60_MEASURE_ERR_ARGUMENT;
    if (exact != 0) {
        meter->cachedIntegrated = exactIntegrated(meter->blockPowers.data(), meter->blockPowers.size());
        meter->cachedRange = exactRange(meter->shortTermPowers.data(), meter->shortTermPowers.size());
        meter->cachedAt = meter->blocksAppended;
    } else if (meter->cachedAt < 0 || meter->blocksAppended - meter->cachedAt >= N60_MEASURE_LOUDNESS_REFRESH_BLOCKS) {
        meter->cachedIntegrated = meter->blockHistogram.integrated();
        meter->cachedRange = meter->shortTermHistogram.range();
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
    const size_t blocks = meter->blockPowers.size();
    readout->measuredSeconds = static_cast<double>(blocks > 0 ? blocks + 3 : 0) * 0.1;
    return N60_MEASURE_OK;
}

double n60_measure_loudness_integrated(const double *blockPowers, uint64_t count) {
    if (count > 0 && blockPowers == nullptr) return kNaN;
    return exactIntegrated(blockPowers, count);
}

double n60_measure_loudness_range(const double *shortTermPowers, uint64_t count) {
    if (count > 0 && shortTermPowers == nullptr) return kNaN;
    return exactRange(shortTermPowers, count);
}

}  // extern "C"
