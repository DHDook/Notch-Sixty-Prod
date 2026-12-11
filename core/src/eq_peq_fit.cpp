// E21 S15 part 3g (G107): the headphone pages' greedy parametric-EQ fit, moved from the shell's
// HeadphoneResponseFitting.swift (HeadphoneAutoFitter.fitEar) and HeadphoneModelResearchLibrary.swift
// (HeadphoneModelCorrectionDesigner.fit). The rule is documented with n60_eq_fit_peq in n60/graph.h.
//
// Method: greedy forward selection of peaking and shelf sections that minimise the weighted RMS of the residual
// (desired correction minus the sum of the bands' dB responses), then a deterministic coordinate search. Band responses
// use the PEQ stage's own designs (RBJ Audio EQ Cookbook, n60_eq_design_section), so the fit models what plays.
//
// Threading and memory: off-thread design maths (main or worker thread), never the audio callback. Allocates its
// scratch once with nothrow new (a failure returns 0), never throws, single-threaded, deterministic (fixed loop order,
// ties broken by index).
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>

#include "n60/biquad.h"
#include "n60/graph.h"
#include "n60/nothrow_array.hpp"

namespace {

constexpr double kPeakQs[] = {0.5, 1.0, 2.0};
constexpr double kRefinementQs[] = {0.5, 0.7, 1.0, 1.4, 2.0, 2.8, 4.0};
constexpr uint32_t kRefinementQCount = sizeof(kRefinementQs) / sizeof(kRefinementQs[0]);
constexpr double kLowShelfHz = 105.0;
constexpr double kHighShelfHz = 10000.0;
constexpr double kShelfQ = 0.7;
constexpr double kGainStepDb = 0.25;
constexpr uint32_t kRankedCandidates = 12;

class Fitter {
public:
    Fitter(const double *f, uint32_t n, double rate, const n60_eq_fit_options &o) : f_(f), n_(n), rate_(rate), o_(o) {}

    bool allocate() {
        const std::size_t n = n_;
        return weights_.allocate(n) && desired_.allocate(n) && residual_.allocate(n) && trial_.allocate(n) &&
               trialResponse_.allocate(n) && bestResidual_.allocate(n) && bestResponse_.allocate(n) &&
               ranked_.allocate(n) && responses_.allocate(n * N60_EQ_FIT_MAX_BANDS);
    }

    bool run(const double *response, const double *target, n60_eq_fit_result &result) {
        double weightSum = 0;
        for (uint32_t i = 0; i < n_; ++i) {
            weights_[i] = f_[i] <= o_.fitUpperHz ? 1.0 : 0.0;
            weightSum += weights_[i];
        }
        weightSum_ = weightSum > 1 ? weightSum : 1;
        double offset = 0;
        if (o_.flags & N60_EQ_FIT_ALIGN_TARGET) {
            double sum = 0;
            uint32_t used = 0;
            for (uint32_t i = 0; i < n_; ++i) {
                if (f_[i] >= 250 && f_[i] <= 2500) {
                    sum += response[i] - target[i];
                    ++used;
                }
            }
            if (used > 0) offset = sum / used;
        }
        for (uint32_t i = 0; i < n_; ++i) {
            desired_[i] = target[i] + offset - response[i];
            residual_[i] = desired_[i];
        }
        double current = rmse(residual_.data());
        const double original = current;
        const double top = o_.candidateTopHz;
        uint32_t bandCount = 0;

        for (uint32_t round = 0; round < o_.maxBands; ++round) {
            bool found = false;
            double bestRmse = INFINITY;
            n60_eq_band_spec best{};
            const auto consider = [&](const n60_eq_band_spec &band) {
                if (!(band.frequencyHz < top)) return;
                double e;
                if (!trial(band, -1, e)) return;
                if (!(e + o_.improvementDb < current) || !(e < bestRmse)) return;
                bestRmse = e;
                best = band;
                found = true;
                std::memcpy(bestResidual_.data(), trial_.data(), n_ * sizeof(double));
                std::memcpy(bestResponse_.data(), trialResponse_.data(), n_ * sizeof(double));
            };
            uint32_t rankedCount = 0;
            for (uint32_t i = 0; i < n_; ++i)
                if (weights_[i] > 0) ranked_[rankedCount++] = i;
            const double *r = residual_.data();
            std::sort(ranked_.data(), ranked_.data() + rankedCount, [r](uint32_t a, uint32_t b) {
                const double x = std::fabs(r[a]), y = std::fabs(r[b]);
                return x != y ? x > y : a < b;
            });
            const uint32_t take = rankedCount < kRankedCandidates ? rankedCount : kRankedCandidates;
            for (uint32_t k = 0; k < take; ++k) {
                const uint32_t i = ranked_[k];
                for (double q : kPeakQs) consider(make(N60BiquadFilterTypePeaking, f_[i], residual_[i], q));
            }
            if (o_.flags & N60_EQ_FIT_SHELVES) {
                double sum = 0;
                uint32_t used = 0;
                for (uint32_t i = 0; i < n_; ++i)
                    if (f_[i] <= 150) {
                        sum += residual_[i];
                        ++used;
                    }
                if (used > 0) consider(make(N60BiquadFilterTypeLowShelf, kLowShelfHz, sum / used, kShelfQ));
                sum = 0;
                used = 0;
                for (uint32_t i = 0; i < n_; ++i)
                    if (f_[i] >= 8000 && weights_[i] > 0) {
                        sum += residual_[i];
                        ++used;
                    }
                if (used > 0 && o_.fitUpperHz > 8000)
                    consider(make(N60BiquadFilterTypeHighShelf, kHighShelfHz, sum / used, kShelfQ));
            }
            if (!found) break;
            result.bands[bandCount] = best;
            std::memcpy(responses_.data() + std::size_t(bandCount) * n_, bestResponse_.data(), n_ * sizeof(double));
            std::memcpy(residual_.data(), bestResidual_.data(), n_ * sizeof(double));
            current = bestRmse;
            ++bandCount;
        }

        for (uint32_t sweep = 0; sweep < o_.refinementSweeps; ++sweep) {
            for (uint32_t index = 0; index < bandCount; ++index) {
                for (int move = 0; move < 6; ++move) {
                    const int repeats = move >= 4 ? 16 : 1;
                    for (int rep = 0; rep < repeats; ++rep) {
                        const n60_eq_band_spec now = result.bands[index];
                        n60_eq_band_spec proposed = now;
                        apply(move, proposed);
                        proposed.gainDb = clampedGain(proposed.gainDb, proposed);
                        if (proposed.type == now.type && proposed.frequencyHz == now.frequencyHz &&
                            proposed.gainDb == now.gainDb && proposed.q == now.q)
                            break;
                        if (!(proposed.frequencyHz >= 20) || !(proposed.frequencyHz < top)) break;
                        double e;
                        if (!trial(proposed, static_cast<int32_t>(index), e) || !(e + 1e-9 < current)) break;
                        result.bands[index] = proposed;
                        std::memcpy(responses_.data() + std::size_t(index) * n_, trialResponse_.data(),
                                    n_ * sizeof(double));
                        std::memcpy(residual_.data(), trial_.data(), n_ * sizeof(double));
                        current = e;
                    }
                }
            }
        }

        bool any = false;
        double worst = 0;
        for (uint32_t i = 0; i < n_; ++i) {
            if (!(weights_[i] > 0)) continue;
            const double d = std::fabs(residual_[i]) - std::fabs(desired_[i]);
            if (!any || d > worst) worst = d;
            any = true;
        }
        result.bandCount = bandCount;
        result.rmseBeforeDb = original;
        result.rmseAfterDb = current;
        result.worstRegressionDb = any ? worst : 0;
        return true;
    }

private:
    double rmse(const double *r) const {
        double s = 0;
        for (uint32_t i = 0; i < n_; ++i) s += weights_[i] * r[i] * r[i];
        return std::sqrt(s / weightSum_);
    }

    double clampedGain(double gain, const n60_eq_band_spec &band) const {
        const double limit = (band.type == N60BiquadFilterTypeHighShelf || band.frequencyHz > o_.highBoostAboveHz)
                                 ? o_.maxBoostHighDb
                                 : o_.maxBoostDb;
        return std::min(limit, std::max(o_.minGainDb, gain));
    }

    n60_eq_band_spec make(uint32_t type, double hz, double gain, double q) const {
        n60_eq_band_spec band{};
        band.type = type;
        band.frequencyHz = hz;
        band.q = q;
        band.gainDb = clampedGain(gain, band);
        return band;
    }

    static uint32_t nearestRung(double q) {
        uint32_t k = 0;
        for (uint32_t i = 1; i < kRefinementQCount; ++i)
            if (std::fabs(kRefinementQs[i] - q) < std::fabs(kRefinementQs[k] - q)) k = i;
        return k;
    }

    static void apply(int move, n60_eq_band_spec &band) {
        const double step = std::pow(2.0, 1.0 / 12.0);
        switch (move) {
        case 0: band.frequencyHz *= step; break;
        case 1: band.frequencyHz /= step; break;
        case 2: {
            const uint32_t k = nearestRung(band.q);
            if (k + 1 < kRefinementQCount) band.q = kRefinementQs[k + 1];
            break;
        }
        case 3: {
            const uint32_t k = nearestRung(band.q);
            if (k > 0) band.q = kRefinementQs[k - 1];
            break;
        }
        case 4: band.gainDb += kGainStepDb; break;
        default: band.gainDb -= kGainStepDb; break;
        }
    }

    // The band's response into trialResponse_ and the residual with it (replacing band `replacing`) into trial_.
    bool trial(const n60_eq_band_spec &band, int32_t replacing, double &error) {
        const uint32_t options = N60_EQ_BANDS_STRICT | ((o_.flags & N60_EQ_FIT_FLOAT) ? N60_EQ_BANDS_FLOAT : 0u);
        if (n60_eq_bands_response(&band, 1, rate_, options, f_, n_, nullptr, nullptr, trialResponse_.data()) != 1)
            return false;
        const double *old = replacing >= 0 ? responses_.data() + std::size_t(replacing) * n_ : nullptr;
        for (uint32_t i = 0; i < n_; ++i) {
            double next = residual_[i] - trialResponse_[i];
            if (old) next += old[i];
            trial_[i] = next;
        }
        error = rmse(trial_.data());
        return std::isfinite(error);
    }

    const double *f_;
    uint32_t n_;
    double rate_;
    n60_eq_fit_options o_;
    double weightSum_ = 1;
    n60::NothrowArray<double> weights_, desired_, residual_, trial_, trialResponse_, bestResidual_, bestResponse_,
        responses_;
    n60::NothrowArray<uint32_t> ranked_;
};

}  // namespace

extern "C" int32_t n60_eq_fit_peq(const double *frequencies, const double *response, const double *target,
                                  uint32_t count, double sampleRate, const n60_eq_fit_options *options,
                                  n60_eq_fit_result *result) {
    if (frequencies == nullptr || response == nullptr || target == nullptr || options == nullptr || result == nullptr)
        return 0;
    if (count == 0 || count > N60_EQ_FIT_MAX_POINTS || options->structSize < sizeof(n60_eq_fit_options) ||
        result->structSize < sizeof(n60_eq_fit_result) || options->maxBands < 1 ||
        options->maxBands > N60_EQ_FIT_MAX_BANDS || options->refinementSweeps > N60_EQ_FIT_MAX_SWEEPS ||
        !std::isfinite(sampleRate) || !(sampleRate > 0))
        return 0;
    // fitUpperHz, candidateTopHz and highBoostAboveHz may be +inf (no limit); NaN anywhere is refused, and so is any
    // non-finite response, target or frequency (a NaN residual would break the candidate ranking).
    if (std::isnan(options->fitUpperHz) || std::isnan(options->candidateTopHz) ||
        std::isnan(options->highBoostAboveHz) || !std::isfinite(options->improvementDb) ||
        !std::isfinite(options->minGainDb) || !std::isfinite(options->maxBoostDb) ||
        !std::isfinite(options->maxBoostHighDb))
        return 0;
    for (uint32_t i = 0; i < count; ++i)
        if (!std::isfinite(frequencies[i]) || !std::isfinite(response[i]) || !std::isfinite(target[i])) return 0;
    const uint32_t size = result->structSize;
    std::memset(result, 0, sizeof(n60_eq_fit_result));
    result->structSize = size;
    Fitter fitter(frequencies, count, sampleRate, *options);
    if (!fitter.allocate()) return 0;
    return fitter.run(response, target, *result) ? 1 : 0;
}
