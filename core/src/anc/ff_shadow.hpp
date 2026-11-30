#pragma once

// E4 S9a: broadband feed-forward canceller in shadow mode (1 reference x 2
// outputs x 1 error, block FxLMS at the decimated rate). The C interface, the
// update rules and the threading contract are documented in N60Fxlms.h.

#include "n60/fxlms.hpp"

#include <array>
#include <cstdint>
#include <optional>

namespace n60::anc {

// Second-order section, transposed direct form II.
struct Biquad {
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;
    double z1 = 0, z2 = 0;
    // RBJ Audio EQ Cookbook second-order Butterworth (Q = 1 / sqrt 2); two in
    // cascade make the fourth-order Linkwitz-Riley band edge. Corner in
    // cycles per sample.
    void lowPass(double cyclesPerSample) noexcept;
    void highPass(double cyclesPerSample) noexcept;
    double run(double x) noexcept;  // flushes decaying state to zero
    void reset() noexcept { z1 = z2 = 0; }
};

class FeedForwardShadow {
public:
    static constexpr std::uint32_t kChannels = 2;
    static constexpr std::uint32_t kLineLength = 1024;  // >= max bulk delay + max taps

    // Control plane. The config must already be valid.
    explicit FeedForwardShadow(const N60FeedForwardShadowConfig &config) noexcept;
    // Sizes every buffer and finishes construction (control thread). False on out-of-memory (G25).
    [[nodiscard]] bool init() noexcept;

    bool setPath(std::uint32_t channel, std::uint32_t bulkDelay, const float *taps,
                 std::uint32_t count) noexcept;
    bool setSeed(const float *left, const float *right, std::uint32_t count) noexcept;
    void process(const float *reference, const float *error, std::uint32_t frames) noexcept;
    void markDiscontinuity() noexcept;
    void reset() noexcept;
    // E4 S22b1 echo stage (see N60Fxlms.h).
    bool setEcho(std::uint32_t channel, std::uint32_t bulkDelay, const float *taps,
                 std::uint32_t count) noexcept;
    void pushDrive(const float *left, const float *right, std::uint32_t frames) noexcept;
    bool setDriveTiming(std::uint64_t micFrame, double driveFrame, double ratio) noexcept;
    void restartDrive(std::uint64_t nextDriveFrame) noexcept;
    N60FeedForwardShadowStatus status() const noexcept;
    void copyWeights(std::uint32_t channel, float *out, std::uint32_t count) const noexcept;

private:
    static constexpr std::uint32_t kLine = kLineLength;
    static constexpr std::uint32_t kMask = kLine - 1;

    void adapt(double reference, double error) noexcept;
    void limitWeights() noexcept;
    void tieWeights() noexcept;
    void restartFilters() noexcept;
    void restoreSeed() noexcept;
    // Echo stage.
    void restartEcho() noexcept;
    bool prepareDrive() noexcept;   // fills the read-ahead drive line for this fd sample
    double driveAt(std::uint32_t channel, std::int64_t sample) const noexcept;
    void search(double referenceBand) noexcept;
    void finishSearch() noexcept;

    static constexpr std::uint32_t kDriveHistory = 16384;   // decimated drive samples
    static constexpr std::uint32_t kDriveLine = 2048;       // read-ahead drive at fd
    static constexpr std::uint32_t kMaxLag = 96;            // +/-10 ms at fd <= 8 kHz is 80
    static constexpr double kSearchSeconds = 5.0;
    static constexpr double kLockThreshold = 0.7;
    static constexpr double kActivePower = 1e-5;            // -50 dBFS mean square

    // Fixed configuration.
    double decimatedRate_;
    std::uint32_t taps_;
    std::uint32_t blockFrames_;
    double peakGainLimit_;
    bool commonMode_ = false;   // E26 S3b: channels share one weight set
    double meterAlpha_;

    Decimator referenceDecimator_;
    Decimator errorDecimator_;
    std::array<Biquad, 4> referenceBand_{};  // high-pass x2, low-pass x2
    std::array<Biquad, 4> errorBand_{};
    std::array<BlockFxlms, kChannels> cores_;
    std::array<n60::NothrowArray<double>, kChannels> path_;   // capacity N60_FXLMS_MAX_PATH_TAPS
    std::array<std::uint32_t, kChannels> pathCount_{};
    std::array<std::uint32_t, kChannels> delay_{};
    std::array<n60::NothrowArray<float>, kChannels> seed_;

    n60::NothrowArray<double> referenceLine_;
    std::array<n60::NothrowArray<double>, kChannels> outputLine_;
    std::uint32_t position_ = 0;
    std::uint32_t blockFill_ = 0;

    double measured_ = 0;
    double predicted_ = 0;
    std::array<double, kChannels> output_{};
    std::uint64_t decimatedSamples_ = 0;
    std::uint64_t sinceRestart_ = 0;
    std::uint64_t gaps_ = 0;
    std::uint64_t modelResets_ = 0;
    std::uint64_t gainLimited_ = 0;

    // Echo stage (inert while driveRate_ == 0 or no echo model is set).
    double driveRate_ = 0;
    std::uint32_t lead_ = 0;          // read-ahead and search half-width, fd samples
    std::array<std::optional<Decimator>, kChannels> driveDecimator_;   // present only with a drive rate
    std::array<n60::NothrowArray<double>, kChannels> driveHistory_;
    std::uint64_t driveDecimated_ = 0;   // decimated drive samples produced since restart
    std::uint64_t driveFrames_ = 0;      // native drive frames; index of the next frame
    std::uint64_t driveBaseFrame_ = 0;   // drive frame index at the last restart
    std::uint64_t referenceFrames_ = 0;
    std::int64_t referenceCentre_ = 0;   // native centre of the sample being processed
    bool timingValid_ = false;
    std::uint64_t timingMicFrame_ = 0;
    double timingDriveFrame_ = 0;
    double timingRatio_ = 1;
    std::array<n60::NothrowArray<float>, kChannels> echo_;   // capacity N60_FF_SHADOW_MAX_BULK_DELAY
    std::array<std::uint32_t, kChannels> echoCount_{};
    std::array<std::uint32_t, kChannels> echoDelay_{};
    bool echoSet_ = false;
    std::array<n60::NothrowArray<double>, kChannels> driveLine_;   // read-ahead drive at fd
    n60::NothrowArray<double> echoLine_;      // predicted leakage at read-ahead time
    n60::NothrowArray<double> predictedBandLine_;
    std::array<Biquad, 4> predictedBand_{};
    std::array<Biquad, 4> beforeBand_{};
    std::uint32_t echoPosition_ = 0;
    std::uint32_t drivePrepared_ = 0;    // samples of driveLine_ valid since restart
    bool locked_ = false;
    std::int32_t offset_ = 0;
    double drivePower_ = 0;
    double referenceBefore_ = 0;
    double referenceAfter_ = 0;
    n60::NothrowArray<double> correlation_;
    double searchXX_ = 0;
    double searchPP_ = 0;
    std::uint64_t searchSamples_ = 0;
    float searchPeak_ = 0;
    std::uint64_t searchRestarts_ = 0;
    std::uint64_t driveStarved_ = 0;
};

}  // namespace n60::anc
