// E38 S1: moving-microphone spatial average (n60/measure.h v7, "Moving-microphone spatial average").
//
// Off-thread maths, not a graph stage. create allocates every buffer (frame, FFT plan, accumulators, grid tables,
// median scratch); push, snapshot and finish allocate nothing, take no locks and never throw. Deterministic: bins and
// frames are summed in index order, the median is an nth_element over a copy in preallocated scratch.
//
// Derivation (see docs/epics/E38.md, design note "Moving-mic average"): the excitation x is periodic with period P, so
// for a still mic behind a linear system h the steady-state capture y is periodic too and one rectangular frame of P
// samples has DFT Y_k = H(f_k) X_k exactly (circular convolution, no leakage, no alignment: a time shift only rotates
// the phase). With a moving mic, H changes slowly over the take; averaging |Y_k|^2 over the frames gives
// mean |H_k|^2 |X_k|^2, the spatial power average at the bin. |X_k| is known in closed form (noiseTableMagnitude, the
// same function the generator's table is built from), so |H_k|^2 = P_k / |X_k|^2 without a reference channel.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <new>
#include <vector>

#include "excitation.hpp"
#include "n60/measure.h"
#include "offline_fft.hpp"

namespace {

constexpr double kFloorDb = -240.0;
constexpr double kTiny = 1e-300;

bool isPow2(uint32_t v) { return v != 0 && (v & (v - 1)) == 0; }

bool validParams(const n60_measure_movavg_params *p) {
    if (p == nullptr || p->struct_size < sizeof(n60_measure_movavg_params)) return false;
    const double fs = p->sample_rate;
    if (!std::isfinite(fs) || fs < 8000.0 || fs > 768000.0) return false;
    if (!isPow2(p->period_frames) || p->period_frames < 256u || p->period_frames > N60_MEASURE_MOVAVG_PERIOD_MAX) return false;
    // The generator's band-edge rule (stages_generator.cpp): 10 Hz .. 0.45 fs, high >= 1.05 low.
    const auto in = [](double v, double lo, double hi) { return std::isfinite(v) && v >= lo && v <= hi; };
    if (!in(p->low_hz, 10.0, 0.45 * fs) || !in(p->high_hz, 10.0, 0.45 * fs) || !(p->high_hz >= 1.05 * p->low_hz)) return false;
    if (!in(p->level_dbfs, -120.0, 0.0)) return false;
    if (!std::isfinite(p->grid_start_hz) || !std::isfinite(p->grid_end_hz) || !(p->grid_start_hz > 0.0) ||
        !(p->grid_end_hz > p->grid_start_hz))
        return false;
    if (p->grid_points < 2 || p->grid_points > 65536u) return false;
    if (!in(p->reject_db, 0.1, 120.0) || !in(p->clip_level, 0.01, 1.0) || !in(p->max_reject_fraction, 0.0, 1.0)) return false;
    if (!in(p->snr_db, -60.0, 120.0) || !in(p->snr_centre_hz, 1.0, 0.5 * fs)) return false;
    if (p->min_frames < 1 || p->max_frames < 1 || p->max_frames > 1048576u || p->min_frames > p->max_frames) return false;
    return true;
}

}  // namespace

struct n60_measure_movavg {
    n60_measure_movavg_params p{};
    uint32_t n = 0;     // period
    uint32_t half = 0;  // n / 2
    n60::fft::offline::RealPlan plan;
    std::vector<double> frame;                    // n
    std::vector<n60::fft::offline::Cplx> spec;    // half + 1
    std::vector<double> excitationPower;          // |X_k|^2 x level^2, half + 1
    std::vector<double> signalSum;                // sum over accepted frames of |Y_k|^2
    std::vector<double> noiseSum;                 // sum over noise frames of |Y_k|^2
    std::vector<double> gridHz;                   // points
    std::vector<int64_t> cellLower, cellUpper;    // inclusive bin range per point (upper < lower: empty cell)
    std::vector<double> levels;                   // in-band dB of each frame that passed clip and dropout checks
    std::vector<double> scratch;                  // median workspace, max_frames
    uint32_t bandLow = 1, bandHigh = 1;           // in-band bins
    uint32_t fill = 0;
    uint32_t kind = N60_MEASURE_MOVAVG_DISCARD;
    bool frameClipped = false;
    bool frameDropout = false;
    uint32_t accepted = 0, rejectedClipped = 0, rejectedDropout = 0, rejectedLevel = 0, noiseFrames = 0;
    uint32_t noiseSkipped = 0, refusedFrames = 0;
    double lastLevelDb = 0.0;
    double minAcceptedDb = 0.0, maxAcceptedDb = 0.0;
};

namespace {

// Power mean of fn(k) over the cell's bins, or a linear interpolation in power between the two bins around the point's
// frequency when the cell holds no bin (low frequencies on a dense grid).
template <typename Fn>
double cellMean(const n60_measure_movavg *a, uint32_t point, Fn fn) {
    const int64_t lo = a->cellLower[point];
    const int64_t hi = a->cellUpper[point];
    if (hi >= lo) {
        double s = 0.0;
        for (int64_t k = lo; k <= hi; ++k) s += fn(static_cast<uint32_t>(k));
        return s / static_cast<double>(hi - lo + 1);
    }
    const double fb = a->gridHz[point] * static_cast<double>(a->n) / a->p.sample_rate;
    int64_t b0 = static_cast<int64_t>(std::floor(fb));
    b0 = std::clamp<int64_t>(b0, 1, static_cast<int64_t>(a->half) - 1);
    const double t = std::clamp(fb - static_cast<double>(b0), 0.0, 1.0);
    return (1.0 - t) * fn(static_cast<uint32_t>(b0)) + t * fn(static_cast<uint32_t>(b0 + 1));
}

void spectrumPower(n60_measure_movavg *a) {
    n60::fft::offline::realForwardPlanned(a->plan, a->frame.data(), a->spec.data());
}

double inBandDb(const n60_measure_movavg *a) {
    double s = 0.0;
    for (uint32_t k = a->bandLow; k <= a->bandHigh; ++k) s += a->spec[k].re * a->spec[k].re + a->spec[k].im * a->spec[k].im;
    // Two-sided mean square of the in-band part: 2 sum |Y_k|^2 / n^2.
    const double nn = static_cast<double>(a->n);
    return 10.0 * std::log10(2.0 * s / (nn * nn) + kTiny);
}

void closeFrame(n60_measure_movavg *a) {
    const uint32_t kind = a->kind;
    const bool clipped = a->frameClipped;
    const bool dropout = a->frameDropout;
    a->fill = 0;
    a->frameClipped = false;
    a->frameDropout = false;
    if (kind == N60_MEASURE_MOVAVG_NOISE) {
        if (clipped || dropout) {  // a disturbed silence frame is skipped (reported, not averaged)
            ++a->noiseSkipped;
            return;
        }
        spectrumPower(a);
        for (uint32_t k = 0; k <= a->half; ++k) a->noiseSum[k] += a->spec[k].re * a->spec[k].re + a->spec[k].im * a->spec[k].im;
        ++a->noiseFrames;
        return;
    }
    if (kind != N60_MEASURE_MOVAVG_SIGNAL) return;
    if (clipped) {
        ++a->rejectedClipped;
        return;
    }
    if (dropout) {
        ++a->rejectedDropout;
        return;
    }
    if (a->levels.size() >= a->p.max_frames) {  // full: later frames are refused and counted
        ++a->refusedFrames;
        return;
    }
    spectrumPower(a);
    const double db = inBandDb(a);
    a->levels.push_back(db);  // capacity reserved at create: no allocation
    const size_t count = a->levels.size();
    std::copy(a->levels.begin(), a->levels.end(), a->scratch.begin());
    const size_t mid = (count - 1) / 2;  // lower median
    std::nth_element(a->scratch.begin(), a->scratch.begin() + static_cast<std::ptrdiff_t>(mid),
                     a->scratch.begin() + static_cast<std::ptrdiff_t>(count));
    const double median = a->scratch[mid];
    a->lastLevelDb = db - median;
    if (std::fabs(db - median) > a->p.reject_db) {
        ++a->rejectedLevel;
        return;
    }
    for (uint32_t k = 0; k <= a->half; ++k) a->signalSum[k] += a->spec[k].re * a->spec[k].re + a->spec[k].im * a->spec[k].im;
    if (a->accepted == 0) {
        a->minAcceptedDb = a->maxAcceptedDb = db;
    } else {
        a->minAcceptedDb = std::min(a->minAcceptedDb, db);
        a->maxAcceptedDb = std::max(a->maxAcceptedDb, db);
    }
    ++a->accepted;
}

void fillStatus(const n60_measure_movavg *a, n60_measure_movavg_status *s) {
    s->accepted_frames = a->accepted;
    s->rejected_clipped = a->rejectedClipped;
    s->rejected_dropout = a->rejectedDropout;
    s->rejected_level = a->rejectedLevel;
    s->rejected_frames = a->rejectedClipped + a->rejectedDropout + a->rejectedLevel;
    s->noise_frames = a->noiseFrames;
    s->noise_frames_skipped = a->noiseSkipped;
    s->refused_frames = a->refusedFrames;
    s->last_frame_level_db = a->lastLevelDb;
    s->frame_spread_db = a->accepted >= 2 ? a->maxAcceptedDb - a->minAcceptedDb : 0.0;
    s->usable_low_hz = 0.0;
    s->usable_high_hz = 0.0;
}

void writeGrid(const n60_measure_movavg *a, double *frequency_hz, double *magnitude_db) {
    const uint32_t points = a->p.grid_points;
    const double inv = a->accepted > 0 ? 1.0 / static_cast<double>(a->accepted) : 0.0;
    for (uint32_t i = 0; i < points; ++i) {
        if (frequency_hz != nullptr) frequency_hz[i] = a->gridHz[i];
        if (magnitude_db == nullptr) continue;
        if (a->accepted == 0) {
            magnitude_db[i] = kFloorDb;
            continue;
        }
        const double h2 = cellMean(a, i, [a, inv](uint32_t k) {
            const double x2 = a->excitationPower[k];
            return x2 > kTiny ? a->signalSum[k] * inv / x2 : 0.0;
        });
        magnitude_db[i] = h2 > 0.0 ? std::max(kFloorDb, 10.0 * std::log10(h2)) : kFloorDb;
    }
}

}  // namespace

extern "C" {

uint32_t n60_measure_movavg_period(double sample_rate) {
    if (!std::isfinite(sample_rate) || !(sample_rate > 0.0)) return 0;
    uint32_t n = N60_MEASURE_MOVAVG_PERIOD_MIN;
    while (n < N60_MEASURE_MOVAVG_PERIOD_MAX && static_cast<double>(n) < sample_rate) n <<= 1u;
    return n;
}

void n60_measure_movavg_defaults(double sample_rate, n60_measure_movavg_params *params) {
    if (params == nullptr) return;
    n60_measure_movavg_params d{};
    d.struct_size = sizeof(n60_measure_movavg_params);
    d.sample_rate = sample_rate;
    d.period_frames = n60_measure_movavg_period(sample_rate);
    d.low_hz = 20.0;
    // The generator validates its edges as floats against 0.45 fs; round down so the float stays inside.
    d.high_hz = std::min(20000.0, std::floor(0.45 * sample_rate));
    d.level_dbfs = -20.0;
    d.grid_start_hz = 20.0;
    d.grid_end_hz = 20000.0;
    d.grid_points = 512;
    d.reject_db = 10.0;
    d.clip_level = 0.999;
    d.min_frames = 8;
    d.max_reject_fraction = 0.25;
    d.snr_db = 10.0;
    d.snr_centre_hz = 1000.0;
    d.max_frames = 4096;
    *params = d;
}

int32_t n60_measure_movavg_excitation(const n60_measure_movavg_params *params, uint32_t seed, float *out,
                                      uint64_t capacity) {
    if (!validParams(params) || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (seed > 16777216u) return N60_MEASURE_ERR_ARGUMENT;  // the generator's seed range (a float holds it exactly)
    if (capacity < params->period_frames) return N60_MEASURE_ERR_CAPACITY;
    // The generator stores its parameters as floats; build from the same rounded values.
    const double low = static_cast<double>(static_cast<float>(params->low_hz));
    const double high = static_cast<double>(static_cast<float>(params->high_hz));
    const double seedF = static_cast<double>(static_cast<float>(seed));
    if (!n60::measure::buildNoiseTable(n60::measure::NoiseShape::BandPink, params->sample_rate, params->period_frames, low,
                                       high, static_cast<uint64_t>(seedF), out))
        return N60_MEASURE_ERR_SIZE;
    const float gain = static_cast<float>(std::pow(10.0, static_cast<double>(static_cast<float>(params->level_dbfs)) / 20.0));
    for (uint32_t i = 0; i < params->period_frames; ++i) out[i] *= gain;
    return N60_MEASURE_OK;
}

int32_t n60_measure_movavg_create(const n60_measure_movavg_params *params, n60_measure_movavg **out) {
    if (out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    *out = nullptr;
    if (!validParams(params)) return N60_MEASURE_ERR_ARGUMENT;
    auto *a = new (std::nothrow) n60_measure_movavg();
    if (a == nullptr) return N60_MEASURE_ERR_ALLOC;
    a->p = *params;
    a->p.struct_size = sizeof(n60_measure_movavg_params);
    const double fs = params->sample_rate;
    a->n = params->period_frames;
    a->half = a->n / 2;
    if (!n60::fft::offline::realPlanInit(a->plan, a->n)) {
        delete a;
        return N60_MEASURE_ERR_SIZE;
    }
    a->frame.assign(a->n, 0.0);
    a->spec.assign(a->half + 1, n60::fft::offline::Cplx{0.0, 0.0});
    a->excitationPower.assign(a->half + 1, 0.0);
    a->signalSum.assign(a->half + 1, 0.0);
    a->noiseSum.assign(a->half + 1, 0.0);
    a->levels.reserve(params->max_frames);
    a->scratch.assign(params->max_frames, 0.0);

    // |X_k|^2 of the played table: the generator rounds its parameters to float.
    const double low = static_cast<double>(static_cast<float>(params->low_hz));
    const double high = static_cast<double>(static_cast<float>(params->high_hz));
    const double gain = std::pow(10.0, static_cast<double>(static_cast<float>(params->level_dbfs)) / 20.0);
    n60::measure::noiseTableMagnitude(n60::measure::NoiseShape::BandPink, fs, a->n, low, high, a->excitationPower.data());
    for (double &m : a->excitationPower) m = (m * gain) * (m * gain);

    const double binsPerHz = static_cast<double>(a->n) / fs;
    a->bandLow = static_cast<uint32_t>(std::clamp<int64_t>(static_cast<int64_t>(std::ceil(low * binsPerHz)), 1, a->half));
    a->bandHigh = static_cast<uint32_t>(
        std::clamp<int64_t>(static_cast<int64_t>(std::floor(high * binsPerHz)), a->bandLow, a->half));

    // The sweep analyser's grid (room_analysis.cpp, n60_measure_response_grid).
    const uint32_t points = params->grid_points;
    const double minHz = std::max(params->grid_start_hz, fs / static_cast<double>(a->n));
    const double maxHz = std::min(params->grid_end_hz, fs * 0.5 * 0.98);
    if (!(maxHz > minHz)) {
        delete a;
        return N60_MEASURE_ERR_ARGUMENT;
    }
    const double ratio = maxHz / minHz;
    const double halfStep = std::sqrt(std::pow(ratio, 1.0 / static_cast<double>(points - 1)));
    const int64_t nyquist = static_cast<int64_t>(a->half);
    a->gridHz.assign(points, 0.0);
    a->cellLower.assign(points, 0);
    a->cellUpper.assign(points, -1);
    for (uint32_t i = 0; i < points; ++i) {
        const double f = minHz * std::pow(ratio, static_cast<double>(i) / static_cast<double>(points - 1));
        a->gridHz[i] = f;
        a->cellLower[i] = std::max<int64_t>(1, static_cast<int64_t>(std::ceil(f / halfStep * binsPerHz)));
        a->cellUpper[i] = std::min<int64_t>(nyquist, static_cast<int64_t>(std::floor(f * halfStep * binsPerHz)));
    }
    *out = a;
    return N60_MEASURE_OK;
}

void n60_measure_movavg_destroy(n60_measure_movavg *avg) { delete avg; }

int32_t n60_measure_movavg_push(n60_measure_movavg *avg, const float *samples, uint64_t count, uint32_t kind,
                                uint32_t flags) {
    if (avg == nullptr || (samples == nullptr && count > 0) || kind > N60_MEASURE_MOVAVG_SIGNAL ||
        (flags & ~N60_MEASURE_MOVAVG_DROPOUT) != 0)
        return N60_MEASURE_ERR_ARGUMENT;
    if (kind != avg->kind) {  // a change of kind drops the partial frame
        avg->kind = kind;
        avg->fill = 0;
        avg->frameClipped = false;
        avg->frameDropout = false;
    }
    if (kind == N60_MEASURE_MOVAVG_DISCARD) return N60_MEASURE_OK;
    const bool dropout = (flags & N60_MEASURE_MOVAVG_DROPOUT) != 0;
    const double clip = avg->p.clip_level;
    uint64_t at = 0;
    while (at < count) {
        const uint64_t take = std::min<uint64_t>(count - at, avg->n - avg->fill);
        if (dropout) avg->frameDropout = true;
        double *dst = avg->frame.data() + avg->fill;
        bool clipped = avg->frameClipped;
        for (uint64_t i = 0; i < take; ++i) {
            const float s = samples[at + i];
            if (!std::isfinite(s) || std::fabs(static_cast<double>(s)) >= clip) {
                clipped = true;
                dst[i] = 0.0;
            } else {
                dst[i] = static_cast<double>(s);
            }
        }
        avg->frameClipped = clipped;
        avg->fill += static_cast<uint32_t>(take);
        at += take;
        if (avg->fill == avg->n) closeFrame(avg);
    }
    return N60_MEASURE_OK;
}

int32_t n60_measure_movavg_snapshot(const n60_measure_movavg *avg, double *frequency_hz, double *magnitude_db,
                                    uint64_t capacity, n60_measure_movavg_status *status) {
    if (avg == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if ((frequency_hz != nullptr || magnitude_db != nullptr) && capacity < avg->p.grid_points) return N60_MEASURE_ERR_CAPACITY;
    writeGrid(avg, frequency_hz, magnitude_db);
    if (status != nullptr) fillStatus(avg, status);
    return N60_MEASURE_OK;
}

int32_t n60_measure_movavg_finish(const n60_measure_movavg *avg, double *frequency_hz, double *magnitude_db,
                                  double *snr_db_out, uint64_t capacity, n60_measure_movavg_status *status) {
    if (avg == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if ((frequency_hz != nullptr || magnitude_db != nullptr || snr_db_out != nullptr) && capacity < avg->p.grid_points)
        return N60_MEASURE_ERR_CAPACITY;
    writeGrid(avg, frequency_hz, magnitude_db);
    n60_measure_movavg_status st{};
    fillStatus(avg, &st);

    const uint32_t points = avg->p.grid_points;
    // Cell SNR: (S - N) / N with S and N the mean raw power per frame over the cell's bins.
    const double invS = avg->accepted > 0 ? 1.0 / static_cast<double>(avg->accepted) : 0.0;
    const double invN = avg->noiseFrames > 0 ? 1.0 / static_cast<double>(avg->noiseFrames) : 0.0;
    const auto snrAt = [avg, invS, invN](uint32_t i) {
        if (avg->noiseFrames == 0) return 240.0;
        const double s = cellMean(avg, i, [avg, invS](uint32_t k) { return avg->signalSum[k] * invS; });
        const double nz = cellMean(avg, i, [avg, invN](uint32_t k) { return avg->noiseSum[k] * invN; });
        if (!(nz > 0.0)) return 240.0;
        const double excess = s - nz;
        return excess > 0.0 ? std::clamp(10.0 * std::log10(excess / nz), -240.0, 240.0) : -240.0;
    };
    if (snr_db_out != nullptr)
        for (uint32_t i = 0; i < points; ++i) snr_db_out[i] = snrAt(i);

    // The grid point nearest the centre in log frequency.
    uint32_t centre = 0;
    double best = 1e300;
    for (uint32_t i = 0; i < points; ++i) {
        const double d = std::fabs(std::log(avg->gridHz[i] / avg->p.snr_centre_hz));
        if (d < best) {
            best = d;
            centre = i;
        }
    }
    int32_t result = N60_MEASURE_OK;
    const uint32_t total = st.accepted_frames + st.rejected_frames;
    if (avg->accepted < avg->p.min_frames) {
        result = N60_MEASURE_ERR_MOVAVG_TOO_FEW;
    } else if (total > 0 && static_cast<double>(st.rejected_frames) > avg->p.max_reject_fraction * static_cast<double>(total)) {
        result = N60_MEASURE_ERR_MOVAVG_REJECTED;
    }
    if (avg->accepted > 0 && snrAt(centre) >= avg->p.snr_db) {
        uint32_t lo = centre, hi = centre;
        while (lo > 0 && snrAt(lo - 1) >= avg->p.snr_db) --lo;
        while (hi + 1 < points && snrAt(hi + 1) >= avg->p.snr_db) ++hi;
        st.usable_low_hz = avg->gridHz[lo];
        st.usable_high_hz = avg->gridHz[hi];
    } else if (result == N60_MEASURE_OK) {
        result = N60_MEASURE_ERR_MOVAVG_NO_SIGNAL;
    }
    if (status != nullptr) *status = st;
    return result;
}

}  // extern "C"
