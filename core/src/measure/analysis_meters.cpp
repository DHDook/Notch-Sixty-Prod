// Analysis meters and view helpers (E21 S15 part 2, gaps G92 and G94; measure ABI v12).
//
// The program meters the shell's AnalysisMeters.swift used to compute: true peak and crest, K-weighted balance,
// per-band L/R correlation and the 31-band third-octave RTA, plus the per-block view, mix and peak kernels of the
// analysis feeds. Derivations are cited in n60/measure.h: RBJ Audio EQ Cookbook low- and high-pass sections, ITU-R
// BS.1770-4 K-weighting (analogue prototypes designed per rate by bilinear transform) and its Annex 2 4x polyphase
// true-peak structure (coefficients designed here: a Kaiser-windowed sinc), Linkwitz-Riley crossovers as squared
// Butterworth sections, IEC 61260 base-10 third-octave centres and edges.
//
// Threading and memory: worker thread only. Create allocates everything with std::vector (under -fno-exceptions an
// out-of-memory ends the process, as the other offline measurement maths) and the two spectrum plans (ERR_ALLOC);
// process, read and reset allocate nothing and never block. Deterministic: fixed summation order, no threads.
#include <cmath>
#include <cstdint>
#include <limits>
#include <new>
#include <vector>

#include "n60/measure.h"

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kNaN = std::numeric_limits<double>::quiet_NaN();

// Transposed direct form II, double state (the Swift LoudnessBiquad's form, so results match it).
struct Biquad {
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;
    double z1 = 0, z2 = 0;

    inline double process(double x) {
        const double y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }
    void reset() { z1 = 0; z2 = 0; }
};

// RBJ cookbook low-pass and high-pass; the corner is held below 0.49 of the rate.
Biquad lowPass(double frequency, double q, double rate) {
    const double w0 = 2 * kPi * std::fmin(frequency, rate * 0.49) / rate;
    const double alpha = std::sin(w0) / (2 * q);
    const double c = std::cos(w0);
    const double a0 = 1 + alpha;
    Biquad f;
    f.b0 = (1 - c) / 2 / a0; f.b1 = (1 - c) / a0; f.b2 = (1 - c) / 2 / a0;
    f.a1 = -2 * c / a0; f.a2 = (1 - alpha) / a0;
    return f;
}

Biquad highPass(double frequency, double q, double rate) {
    const double w0 = 2 * kPi * std::fmin(frequency, rate * 0.49) / rate;
    const double alpha = std::sin(w0) / (2 * q);
    const double c = std::cos(w0);
    const double a0 = 1 + alpha;
    Biquad f;
    f.b0 = (1 + c) / 2 / a0; f.b1 = -(1 + c) / a0; f.b2 = (1 + c) / 2 / a0;
    f.a1 = -2 * c / a0; f.a2 = (1 - alpha) / a0;
    return f;
}

// BS.1770-4 K-weighting: high shelf then RLB high-pass. The analogue prototype parameters reproduce the coefficients
// the standard publishes for 48 kHz to better than 1e-9.
struct KWeighting {
    Biquad shelf, hp;

    explicit KWeighting(double sampleRate) {
        constexpr double shelfHz = 1681.974450955533, shelfDb = 3.999843853973347, shelfQ = 0.7071752369554196;
        constexpr double hpHz = 38.13547087602444, hpQ = 0.5003270373238773;
        const double rate = std::fmax(sampleRate, 8000.0);
        double k = std::tan(kPi * shelfHz / rate);
        const double vh = std::pow(10.0, shelfDb / 20);
        const double vb = std::pow(vh, 0.4996667741545416);
        double a0 = 1 + k / shelfQ + k * k;
        shelf.b0 = (vh + vb * k / shelfQ + k * k) / a0;
        shelf.b1 = 2 * (k * k - vh) / a0;
        shelf.b2 = (vh - vb * k / shelfQ + k * k) / a0;
        shelf.a1 = 2 * (k * k - 1) / a0;
        shelf.a2 = (1 - k / shelfQ + k * k) / a0;
        k = std::tan(kPi * hpHz / rate);
        a0 = 1 + k / hpQ + k * k;
        hp.b0 = 1; hp.b1 = -2; hp.b2 = 1;
        hp.a1 = 2 * (k * k - 1) / a0;
        hp.a2 = (1 - k / hpQ + k * k) / a0;
    }
    inline double process(double x) { return hp.process(shelf.process(x)); }
    void reset() { shelf.reset(); hp.reset(); }
};

uint32_t framesFor(double rate, double seconds) {
    const double frames = std::round(rate * seconds);
    return frames < 1 ? 1u : static_cast<uint32_t>(frames);
}

// ---- True peak ----

constexpr int kTPFactor = 4;
constexpr int kTPPhase = 12;

struct TruePeakTable {
    double phases[kTPFactor][kTPPhase];

    TruePeakTable() {
        constexpr int taps = kTPFactor * kTPPhase;
        constexpr double beta = 5.0;
        const auto i0 = [](double x) {
            double sum = 1, term = 1;
            for (int k = 1; k < 40; ++k) {
                const double r = x / (2.0 * k);
                term *= r * r;
                sum += term;
            }
            return sum;
        };
        double h[taps];
        const double centre = (taps - 1) / 2.0;
        double total = 0;
        for (int n = 0; n < taps; ++n) {
            const double t = (n - centre) / kTPFactor;
            const double sinc = std::fabs(t) < 1e-12 ? 1.0 : std::sin(kPi * t) / (kPi * t);
            const double r = (n - centre) / centre;
            h[n] = sinc * i0(beta * std::sqrt(1 - r * r)) / i0(beta);
        }
        for (int n = 0; n < taps; ++n) total += h[n];
        for (int n = 0; n < taps; ++n) h[n] = h[n] * kTPFactor / total;
        for (int p = 0; p < kTPFactor; ++p)
            for (int k = 0; k < kTPPhase; ++k) phases[p][k] = h[kTPFactor * k + p];
    }
};

struct TruePeak {
    double history[kTPPhase] = {};
    int position = 0;

    void reset() {
        for (double &v : history) v = 0;
        position = 0;
    }
    inline double process(const TruePeakTable &table, double x) {
        position = (position + 1) % kTPPhase;
        history[position] = x;
        double peak = std::fabs(x);
        for (int p = 0; p < kTPFactor; ++p) {
            double acc = 0;
            for (int k = 0; k < kTPPhase; ++k) acc += table.phases[p][k] * history[(position - k + kTPPhase) % kTPPhase];
            peak = std::fmax(peak, std::fabs(acc));
        }
        return peak;
    }
};

double dbtp(double linear) { return linear > 1e-9 ? 20 * std::log10(linear) : kNaN; }

struct PeakCrest {
    static constexpr int kRecent = 30;
    static constexpr int kCrest = 3;
    TruePeakTable table;
    double rate;
    uint32_t blockFrames;
    TruePeak tp[2];
    uint32_t fill = 0;
    double blockTruePeak = 0;
    double blockPeak[2] = {};
    double blockSum[2] = {};
    double recent[kRecent] = {};
    double crestPeak[2][kCrest] = {};
    double crestSum[2][kCrest] = {};
    uint64_t completed = 0;
    double maxTruePeak = 0;

    explicit PeakCrest(double sampleRate) : rate(sampleRate), blockFrames(framesFor(sampleRate, 0.1)) {}

    void reset() { *this = PeakCrest(rate); }
    void process(const float *l, const float *r, uint64_t frames) {
        for (uint64_t i = 0; i < frames; ++i) {
            const double a = l[i], b = r[i];
            blockTruePeak = std::fmax(blockTruePeak, std::fmax(tp[0].process(table, a), tp[1].process(table, b)));
            blockPeak[0] = std::fmax(blockPeak[0], std::fabs(a));
            blockPeak[1] = std::fmax(blockPeak[1], std::fabs(b));
            blockSum[0] += a * a;
            blockSum[1] += b * b;
            if (++fill == blockFrames) complete();
        }
    }
    void complete() {
        recent[completed % kRecent] = blockTruePeak;
        maxTruePeak = std::fmax(maxTruePeak, blockTruePeak);
        const uint64_t slot = completed % kCrest;
        for (int c = 0; c < 2; ++c) {
            crestPeak[c][slot] = blockPeak[c];
            crestSum[c][slot] = blockSum[c];
            blockPeak[c] = 0;
            blockSum[c] = 0;
        }
        ++completed;
        fill = 0;
        blockTruePeak = 0;
    }
    void read(double *v) const {
        v[0] = v[1] = v[2] = kNaN;
        if (completed == 0) return;
        const uint64_t count = completed < kRecent ? completed : kRecent;
        double last = 0;
        for (uint64_t i = 0; i < count; ++i) last = std::fmax(last, recent[i]);
        v[0] = dbtp(maxTruePeak);
        v[1] = dbtp(last);
        if (completed >= kCrest) {
            const double frames = static_cast<double>(kCrest) * blockFrames;
            bool any = false;
            double crest = -std::numeric_limits<double>::infinity();
            for (int c = 0; c < 2; ++c) {
                double peak = 0, sum = 0;
                for (int i = 0; i < kCrest; ++i) {
                    peak = std::fmax(peak, crestPeak[c][i]);
                    sum += crestSum[c][i];
                }
                const double rms = std::sqrt(sum / frames);
                if (!(rms > 1e-9) || !(peak > 0)) continue;
                crest = std::fmax(crest, 20 * std::log10(peak / rms));
                any = true;
            }
            if (any) v[2] = crest;
        }
    }
};

// ---- Balance ----

struct Balance {
    static constexpr int kBlocks = 30;
    static constexpr int kMinimum = 10;
    double rate;
    uint32_t blockFrames;
    KWeighting k[2];
    uint32_t fill = 0;
    double sum[2] = {};
    double ring[2][kBlocks] = {};
    uint64_t completed = 0;

    explicit Balance(double sampleRate)
        : rate(sampleRate), blockFrames(framesFor(sampleRate, 0.1)), k{KWeighting(sampleRate), KWeighting(sampleRate)} {}

    void reset() { *this = Balance(rate); }
    void process(const float *l, const float *r, uint64_t frames) {
        for (uint64_t i = 0; i < frames; ++i) {
            const double a = k[0].process(l[i]);
            const double b = k[1].process(r[i]);
            sum[0] += a * a;
            sum[1] += b * b;
            if (++fill == blockFrames) {
                const uint64_t slot = completed % kBlocks;
                ring[0][slot] = sum[0] / blockFrames;
                ring[1][slot] = sum[1] / blockFrames;
                ++completed;
                fill = 0;
                sum[0] = sum[1] = 0;
            }
        }
    }
    void read(double *v) const {
        v[0] = kNaN;
        if (completed < kMinimum) return;
        const uint64_t count = completed < kBlocks ? completed : kBlocks;
        double left = 0, right = 0;
        for (uint64_t i = 0; i < count; ++i) {
            left += ring[0][i];
            right += ring[1][i];
        }
        left /= static_cast<double>(count);
        right /= static_cast<double>(count);
        const double louder = std::fmax(left, right);
        if (!(louder > 1e-12)) return;
        const double floor = std::fmax(louder * 1e-9, 1e-15);
        const double value = 10 * std::log10(std::fmax(left, floor) / std::fmax(right, floor));
        v[0] = std::fmin(std::fmax(value, -N60_MEASURE_BALANCE_CLAMP_DB), N60_MEASURE_BALANCE_CLAMP_DB);
    }
};

// ---- Per-band correlation ----

struct Split {
    Biquad low[2], high[2];
    Split() = default;
    Split(double frequency, double rate) {
        const double q = std::sqrt(0.5);
        low[0] = low[1] = lowPass(frequency, q, rate);
        high[0] = high[1] = highPass(frequency, q, rate);
    }
    inline void split(double x, double &lo, double &hi) {
        lo = low[1].process(low[0].process(x));
        hi = high[1].process(high[0].process(x));
    }
};

struct BandCorrelation {
    static constexpr int kBlocks = 6;
    static constexpr int kBands = 3;
    double rate;
    uint32_t blockFrames;
    Split lower[2], upper[2];  // per channel: 200 Hz, then 2 kHz on the upper part
    uint32_t fill = 0;
    double cross[kBands] = {}, energyL[kBands] = {}, energyR[kBands] = {};
    double ring[kBands][kBlocks * 3] = {};
    uint64_t completed = 0;

    explicit BandCorrelation(double sampleRate) : rate(sampleRate), blockFrames(framesFor(sampleRate, 0.05)) {
        for (int c = 0; c < 2; ++c) {
            lower[c] = Split(200.0, sampleRate);
            upper[c] = Split(2000.0, sampleRate);
        }
    }
    void reset() { *this = BandCorrelation(rate); }
    inline void bands(int c, double x, double out[kBands]) {
        double hi = 0;
        lower[c].split(x, out[0], hi);
        upper[c].split(hi, out[1], out[2]);
    }
    void process(const float *l, const float *r, uint64_t frames) {
        for (uint64_t i = 0; i < frames; ++i) {
            double a[kBands], b[kBands];
            bands(0, l[i], a);
            bands(1, r[i], b);
            for (int k = 0; k < kBands; ++k) {
                cross[k] += a[k] * b[k];
                energyL[k] += a[k] * a[k];
                energyR[k] += b[k] * b[k];
            }
            if (++fill == blockFrames) {
                const uint64_t slot = completed % kBlocks;
                for (int k = 0; k < kBands; ++k) {
                    ring[k][slot * 3] = cross[k];
                    ring[k][slot * 3 + 1] = energyL[k];
                    ring[k][slot * 3 + 2] = energyR[k];
                    cross[k] = energyL[k] = energyR[k] = 0;
                }
                ++completed;
                fill = 0;
            }
        }
    }
    void read(double *v) const {
        for (int k = 0; k < kBands; ++k) v[k] = kNaN;
        if (completed < kBlocks) return;
        for (int k = 0; k < kBands; ++k) {
            double c = 0, l = 0, r = 0;
            for (int s = 0; s < kBlocks; ++s) {
                c += ring[k][s * 3];
                l += ring[k][s * 3 + 1];
                r += ring[k][s * 3 + 2];
            }
            const double d = std::sqrt(l * r);
            if (!(d > 1e-12)) continue;
            v[k] = std::fmin(std::fmax(c / d, -1.0), 1.0);
        }
    }
};

// ---- Third-octave RTA ----

double bandCentre(int n) { return 1000.0 * std::pow(10.0, n / 10.0); }

uint32_t rtaDecimation(double rate) {
    uint32_t d = 1;
    while (rate / d > 50000.0) d *= 2;
    return d;
}

uint32_t rtaHighSize(double rate) {
    uint32_t size = 256;
    while (static_cast<double>(size) < rate / 50.0) size *= 2;
    return size;
}

// Fractional-bin integration of one-sided bin power into bands [first, first + count) of the 31.
struct BandMap {
    std::vector<uint32_t> start;
    std::vector<uint32_t> offset;  // offset[b] .. offset[b + 1] index `weights`
    std::vector<double> weights;

    void build(int firstIndex, int count, uint32_t size, double rate) {
        const double df = rate / size;
        const int64_t top = size / 2;
        const double edge = std::pow(10.0, 0.05);
        start.assign(count, 0);
        offset.assign(count + 1, 0);
        weights.clear();
        weights.reserve(static_cast<size_t>(top));
        for (int b = 0; b < count; ++b) {
            const double fc = bandCentre(firstIndex + b);
            const double lo = fc / edge / df, hi = fc * edge / df;
            int64_t first = static_cast<int64_t>(std::floor(lo + 0.5));
            if (first < 1) first = 1;
            int64_t last = static_cast<int64_t>(std::floor(hi + 0.5));
            if (last > top - 1) last = top - 1;
            start[b] = static_cast<uint32_t>(first);
            for (int64_t k = first; k <= last; ++k) {
                const double overlap = std::fmin(hi, k + 0.5) - std::fmax(lo, k - 0.5);
                weights.push_back(std::fmax(overlap, 0.0));
            }
            offset[b + 1] = static_cast<uint32_t>(weights.size());
        }
    }
    void integrate(const double *power, uint64_t bins, double *out) const {
        for (size_t b = 0; b + 1 < offset.size(); ++b) {
            double sum = 0;
            for (uint32_t i = offset[b]; i < offset[b + 1]; ++i) {
                const uint64_t k = start[b] + (i - offset[b]);
                if (k < bins) sum += weights[i] * power[k];
            }
            out[b] = sum;
        }
    }
};

struct ThirdOctave {
    static constexpr uint32_t kLowSize = N60_MEASURE_THIRD_OCTAVE_LOW_SIZE;
    static constexpr int kLowBands = N60_MEASURE_THIRD_OCTAVE_LOW_BANDS;
    static constexpr int kBands = N60_MEASURE_THIRD_OCTAVE_BANDS;
    uint32_t decimation = 1;
    uint32_t highSize = 256;
    BandMap lowMap, highMap;
    Biquad lowFilters[2][4];
    int lowFilterCount = 0;
    uint32_t phase = 0;
    std::vector<float> lowRing[2], highRing[2];
    uint32_t lowWrite = 0, highWrite = 0, lowCount = 0, highCount = 0;
    std::vector<float> lowWindow, highWindow, work;
    double lowWindowPower = 0, highWindowPower = 0;
    std::vector<double> scratch, lowPower, highPower;
    n60_measure_spectrum_plan *lowPlan = nullptr;
    n60_measure_spectrum_plan *highPlan = nullptr;

    ~ThirdOctave() {
        n60_measure_spectrum_plan_destroy(lowPlan);
        n60_measure_spectrum_plan_destroy(highPlan);
    }

    static void hann(std::vector<float> &w, uint32_t n, double &power) {
        w.assign(n, 0.0f);
        power = 0;
        for (uint32_t i = 0; i < n; ++i) {
            w[i] = static_cast<float>(0.5 - 0.5 * std::cos(2 * kPi * i / n));
            power += static_cast<double>(w[i]) * w[i];
        }
    }

    int32_t init(double rate) {
        decimation = rtaDecimation(rate);
        highSize = rtaHighSize(rate);
        const double lowRate = rate / decimation;
        lowMap.build(-17, kLowBands, kLowSize, lowRate);
        highMap.build(-17 + kLowBands, kBands - kLowBands, highSize, rate);
        if (decimation > 1) {
            // 8th-order Butterworth as four sections at a quarter of the decimated rate.
            static constexpr double qs[4] = {0.5098, 0.6013, 0.9000, 2.5629};
            for (int c = 0; c < 2; ++c)
                for (int f = 0; f < 4; ++f) lowFilters[c][f] = lowPass(lowRate * 0.25, qs[f], rate);
            lowFilterCount = 4;
        }
        for (int c = 0; c < 2; ++c) {
            lowRing[c].assign(kLowSize, 0.0f);
            highRing[c].assign(highSize, 0.0f);
        }
        hann(lowWindow, kLowSize, lowWindowPower);
        hann(highWindow, highSize, highWindowPower);
        const uint32_t largest = highSize > kLowSize ? highSize : kLowSize;
        work.assign(largest, 0.0f);
        scratch.assign(largest / 2 + 1, 0.0);
        lowPower.assign(kLowSize / 2 + 1, 0.0);
        highPower.assign(highSize / 2 + 1, 0.0);
        if (n60_measure_spectrum_plan_create(kLowSize, &lowPlan) != N60_MEASURE_OK) return N60_MEASURE_ERR_ALLOC;
        if (n60_measure_spectrum_plan_create(highSize, &highPlan) != N60_MEASURE_OK) return N60_MEASURE_ERR_ALLOC;
        return N60_MEASURE_OK;
    }

    void reset() {
        for (int c = 0; c < 2; ++c) {
            for (float &v : lowRing[c]) v = 0;
            for (float &v : highRing[c]) v = 0;
            for (int f = 0; f < lowFilterCount; ++f) lowFilters[c][f].reset();
        }
        lowWrite = highWrite = lowCount = highCount = phase = 0;
    }

    void process(const float *l, const float *r, uint64_t frames) {
        for (uint64_t i = 0; i < frames; ++i) {
            highRing[0][highWrite] = l[i];
            highRing[1][highWrite] = r[i];
            if (++highWrite == highSize) highWrite = 0;
            if (highCount < highSize) ++highCount;
            double a = l[i], b = r[i];
            for (int f = 0; f < lowFilterCount; ++f) {
                a = lowFilters[0][f].process(a);
                b = lowFilters[1][f].process(b);
            }
            if (++phase >= decimation) {
                phase = 0;
                lowRing[0][lowWrite] = static_cast<float>(a);
                lowRing[1][lowWrite] = static_cast<float>(b);
                if (++lowWrite == kLowSize) lowWrite = 0;
                if (lowCount < kLowSize) ++lowCount;
            }
        }
    }

    // One-sided power, the mean of the two channels; the core transform is unnormalised (|X[k]|^2).
    void accumulate(const std::vector<float> *rings, uint32_t write, uint32_t size, const std::vector<float> &window,
                    double windowPower, n60_measure_spectrum_plan *plan, std::vector<double> &power) {
        for (double &v : power) v = 0;
        const double scale = 2.0 / (static_cast<double>(size) * windowPower) / 2.0;
        const uint32_t half = size / 2;
        for (int c = 0; c < 2; ++c) {
            for (uint32_t i = 0; i < size; ++i) work[i] = rings[c][(write + i) % size] * window[i];
            n60_measure_spectrum_plan_power(plan, work.data(), scratch.data());
            for (uint32_t k = 1; k < half; ++k) power[k] += scratch[k] * scale;
        }
    }

    void read(double *v) {
        for (int b = 0; b < kBands; ++b) v[b] = kNaN;
        if (lowCount != kLowSize || highCount != highSize) return;
        accumulate(lowRing, lowWrite, kLowSize, lowWindow, lowWindowPower, lowPlan, lowPower);
        accumulate(highRing, highWrite, highSize, highWindow, highWindowPower, highPlan, highPower);
        double bands[kBands];
        lowMap.integrate(lowPower.data(), lowPower.size(), bands);
        highMap.integrate(highPower.data(), highPower.size(), bands + kLowBands);
        constexpr float floorDb = static_cast<float>(N60_MEASURE_THIRD_OCTAVE_FLOOR_DB);
        for (int b = 0; b < kBands; ++b) {
            const double p = bands[b];
            const float db = p > 1e-18 ? std::fmax(static_cast<float>(10 * std::log10(p * 2)), floorDb) : floorDb;
            v[b] = db;
        }
    }
};

}  // namespace

struct n60_measure_meter {
    uint32_t kind = 0;
    double rate = 0;
    PeakCrest *peakCrest = nullptr;
    Balance *balance = nullptr;
    BandCorrelation *correlation = nullptr;
    ThirdOctave *rta = nullptr;

    ~n60_measure_meter() {
        delete peakCrest;
        delete balance;
        delete correlation;
        delete rta;
    }
};

extern "C" {

uint32_t n60_measure_meter_value_count(uint32_t kind) {
    switch (kind) {
        case N60_MEASURE_METER_PEAK_CREST: return 3;
        case N60_MEASURE_METER_BALANCE: return 1;
        case N60_MEASURE_METER_BAND_CORRELATION: return 3;
        case N60_MEASURE_METER_THIRD_OCTAVE: return N60_MEASURE_THIRD_OCTAVE_BANDS;
        default: return 0;
    }
}

int32_t n60_measure_meter_create(uint32_t kind, double sample_rate, n60_measure_meter **meter_out) {
    if (meter_out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    *meter_out = nullptr;
    if (n60_measure_meter_value_count(kind) == 0 || !std::isfinite(sample_rate) || !(sample_rate > 0) ||
        sample_rate > 768000.0)
        return N60_MEASURE_ERR_ARGUMENT;
    auto *m = new (std::nothrow) n60_measure_meter;
    if (m == nullptr) return N60_MEASURE_ERR_ALLOC;
    m->kind = kind;
    m->rate = sample_rate;
    bool ok = true;
    switch (kind) {
        case N60_MEASURE_METER_PEAK_CREST:
            m->peakCrest = new (std::nothrow) PeakCrest(sample_rate);
            ok = m->peakCrest != nullptr;
            break;
        case N60_MEASURE_METER_BALANCE:
            m->balance = new (std::nothrow) Balance(sample_rate);
            ok = m->balance != nullptr;
            break;
        case N60_MEASURE_METER_BAND_CORRELATION:
            m->correlation = new (std::nothrow) BandCorrelation(sample_rate);
            ok = m->correlation != nullptr;
            break;
        default:
            m->rta = new (std::nothrow) ThirdOctave;
            ok = m->rta != nullptr && m->rta->init(sample_rate) == N60_MEASURE_OK;
            break;
    }
    if (!ok) {
        delete m;
        return N60_MEASURE_ERR_ALLOC;
    }
    *meter_out = m;
    return N60_MEASURE_OK;
}

void n60_measure_meter_destroy(n60_measure_meter *meter) { delete meter; }

void n60_measure_meter_reset(n60_measure_meter *meter) {
    if (meter == nullptr) return;
    if (meter->peakCrest) meter->peakCrest->reset();
    if (meter->balance) meter->balance->reset();
    if (meter->correlation) meter->correlation->reset();
    if (meter->rta) meter->rta->reset();
}

int32_t n60_measure_meter_process(n60_measure_meter *meter, const float *left, const float *right, uint64_t frames) {
    if (meter == nullptr || (frames > 0 && (left == nullptr || right == nullptr))) return N60_MEASURE_ERR_ARGUMENT;
    if (meter->peakCrest) meter->peakCrest->process(left, right, frames);
    if (meter->balance) meter->balance->process(left, right, frames);
    if (meter->correlation) meter->correlation->process(left, right, frames);
    if (meter->rta) meter->rta->process(left, right, frames);
    return N60_MEASURE_OK;
}

int32_t n60_measure_meter_read(n60_measure_meter *meter, double *values, uint32_t capacity) {
    if (meter == nullptr || values == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (capacity < n60_measure_meter_value_count(meter->kind)) return N60_MEASURE_ERR_CAPACITY;
    if (meter->peakCrest) meter->peakCrest->read(values);
    if (meter->balance) meter->balance->read(values);
    if (meter->correlation) meter->correlation->read(values);
    if (meter->rta) meter->rta->read(values);
    return N60_MEASURE_OK;
}

uint32_t n60_measure_third_octave_decimation(double sample_rate) {
    return std::isfinite(sample_rate) && sample_rate > 0 && sample_rate <= 768000.0 ? rtaDecimation(sample_rate) : 1u;
}

uint32_t n60_measure_third_octave_high_size(double sample_rate) {
    return std::isfinite(sample_rate) && sample_rate > 0 && sample_rate <= 768000.0 ? rtaHighSize(sample_rate) : 256u;
}

double n60_measure_third_octave_centre(uint32_t band) {
    return band < N60_MEASURE_THIRD_OCTAVE_BANDS ? bandCentre(static_cast<int>(band) - 17) : 0.0;
}

int32_t n60_measure_stereo_view(uint32_t view, const float *left, const float *right, uint64_t frames, float *out_left,
                                float *out_right) {
    if (view > N60_MEASURE_VIEW_SIDE) return N60_MEASURE_ERR_ARGUMENT;
    if (frames > 0 && (left == nullptr || right == nullptr || out_left == nullptr || out_right == nullptr))
        return N60_MEASURE_ERR_ARGUMENT;
    for (uint64_t i = 0; i < frames; ++i) {
        const float l = left[i], r = right[i];
        float a = l, b = r;
        switch (view) {
            case N60_MEASURE_VIEW_LEFT: a = b = l; break;
            case N60_MEASURE_VIEW_RIGHT: a = b = r; break;
            case N60_MEASURE_VIEW_MID: a = b = 0.5f * (l + r); break;
            case N60_MEASURE_VIEW_SIDE: a = b = 0.5f * (l - r); break;
            default: break;
        }
        out_left[i] = a;
        out_right[i] = b;
    }
    return N60_MEASURE_OK;
}

void n60_measure_mix_channels(const float *interleaved, uint32_t stride, const uint32_t *channels, uint32_t channel_count,
                              uint64_t frames, float *out) {
    if (out == nullptr) return;
    for (uint64_t n = 0; n < frames; ++n) out[n] = 0;
    if (interleaved == nullptr || channels == nullptr || stride == 0) return;
    uint32_t used = 0;
    for (uint32_t c = 0; c < channel_count; ++c) {
        if (channels[c] >= stride) continue;
        ++used;
        const float *p = interleaved + channels[c];
        for (uint64_t n = 0; n < frames; ++n) out[n] += p[n * stride];
    }
    if (used == 0) return;
    const float scale = 1.0f / std::sqrt(static_cast<float>(used));
    for (uint64_t n = 0; n < frames; ++n) out[n] *= scale;
}

float n60_measure_peak_abs(const float *x, uint64_t count) {
    if (x == nullptr) return 0.0f;
    float peak = 0.0f;
    for (uint64_t i = 0; i < count; ++i) peak = std::fmax(peak, std::fabs(x[i]));
    return peak;
}

}  // extern "C"
